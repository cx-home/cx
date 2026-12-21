module cx

import encoding.base64
import strings

// ── Semantic JSON Emitter ─────────────────────────────────────────────────────
// Converts CX to a data-oriented JSON (like yaml/toml mapping).

// ── Builder sink (#1242) ──────────────────────────────────────────────────────
// The JSON formatters below append into ONE strings.Builder instead of each
// level returning a fresh string its parent then interpolates or joins. The
// old shape copied a document's text once per nesting level and held every
// intermediate live at the same time (19 MB corpus → 1.4 GB peak RSS). The
// public entry points own the builder and hand back `sb.str()`; the byte
// sequence written is exactly the byte sequence the old string returns
// concatenated to.
//
// json_str / json_typed_str / json_object_sidecar deliberately stay
// string-returning: they are leaf-sized (one scalar, one compact sidecar) and
// their results are also used as VALUES, not just as sink writes.

const semantic_json_sb_cap = 4096

// emit_semantic_json is the DEFAULT `--to=json` lane. It streams: the walk
// below writes JSON straight from the CX Document into the builder, with no
// intermediate JsonVal tree (#1242 phase 2 — see the streaming section at the
// foot of this file). Byte-for-byte what `json_value_pretty(sem_document(doc),
// 0, false, …)` produced, key order included.
pub fn emit_semantic_json(doc Document) string {
	mut sb := strings.new_builder(semantic_json_sb_cap)
	stream_document(doc, 0, mut sb)
	return sb.str()
}

// emit_semantic_json_lossless is the conversions.md §0.2/§2.2.1 lossless JSON
// emit (#444, #475). Three layers stack:
//
//   • value layer (#444): every JSON object whose members carry a CX type the
//     plain representation loses (atom / date / datetime / decimal / bigint /
//     duration / period / bytes / sized numerics) gains a sibling `cx:type`
//     sidecar; typed values in ARRAY positions ride the per-item
//     `{"cx:T": payload}` carrier (§0.2, the JSON image of XML's `<cx:T>`).
//   • structure layer (#475): an ELEMENT emits as the reserved `$tag`
//     envelope (§2.2.1) — name / anchor / merge / id / type / body-ref /
//     attrs (+ `$attr-types`, D3's JSON image) / ordered children / table
//     payload — so element documents round-trip byte-identically
//     (strict-canonical eq). Multi-root documents wrap in `{"$doc": […]}`.
//   • non-collision: user map keys that look reserved (leading `$` or `cx:`)
//     escape behind the `cx:k:` prefix; non-string map keys gain the
//     `cx:key-type` sidecar.
//
// The default lane is untouched — the envelope exists only here. The CX
// importer reconstructs every reserved shape unconditionally
// (apply_lossless_structure / apply_cx_type_sidecar).
pub fn emit_semantic_json_lossless(doc Document) string {
	val := sem_document_lossless(doc)
	mut sb := strings.new_builder(semantic_json_sb_cap)
	if val is JsonTyped {
		// a bare typed-scalar root has no enclosing object for a sidecar —
		// ride the per-item carrier so the type survives at the root too
		json_typed_carrier(val as JsonTyped, 0, mut sb)
	} else {
		json_value_pretty(val, 0, true, mut sb)
	}
	return sb.str()
}

pub fn emit_semantic_json_docs_lossless(docs []Document) string {
	mut sb := strings.new_builder(semantic_json_sb_cap)
	sb.write_u8(`[`)
	for i, d in docs {
		if i > 0 {
			sb.write_u8(`,`)
		}
		json_value_pretty(sem_document_lossless(d), 0, true, mut sb)
	}
	sb.write_u8(`]`)
	return sb.str()
}

// emit_semantic_json_opts is the single semantic element→JSON mapping
// (sem_document) with caller-chosen formatting: `indent` 0 = compact, >0 =
// pretty; `sort_keys` orders object keys. The cx-stdlib/json module routes
// element emit here so module and CLI share ONE element→JSON mapping (codec.md
// §6) — the module supplies compact+sorted for canonical emit, indent=2 for
// pretty.
pub fn emit_semantic_json_opts(doc Document, indent int, sort_keys bool) string {
	val := sem_document(doc)
	mut sb := strings.new_builder(semantic_json_sb_cap)
	json_value_fmt(val, 0, indent, sort_keys, false, mut sb)
	return sb.str()
}

fn json_value_fmt(v JsonVal, depth int, indent int, sort_keys bool, lossless bool, mut sb strings.Builder) {
	match v {
		JsonNull           { sb.write_string('null') }
		JsonTyped          { sb.write_string(json_typed_str(v as JsonTyped)) }
		bool               { sb.write_string(if v as bool { 'true' } else { 'false' }) }
		i64                { sb.write_string((v as i64).str()) }
		f64                { sb.write_string(format_float(v as f64)) }
		string             { sb.write_string(json_str(v as string)) }
		[]JsonVal          { json_array_fmt(v as []JsonVal, depth, indent, sort_keys, lossless, mut sb) }
		map[string]JsonVal { json_object_fmt(v as map[string]JsonVal, depth, indent, sort_keys, lossless, mut sb) }
	}
}

fn json_array_fmt(arr []JsonVal, depth int, indent int, sort_keys bool, lossless bool, mut sb strings.Builder) {
	if arr.len == 0 {
		sb.write_string('[]')
		return
	}
	if indent == 0 {
		sb.write_u8(`[`)
		for i, item in arr {
			if i > 0 {
				sb.write_u8(`,`)
			}
			json_array_item_fmt(item, depth + 1, indent, sort_keys, lossless, mut sb)
		}
		sb.write_u8(`]`)
		return
	}
	pad := ' '.repeat(indent)
	ind := pad.repeat(depth + 1)
	close_ind := pad.repeat(depth)
	sb.write_string('[\n')
	for i, item in arr {
		if i > 0 {
			sb.write_string(',\n')
		}
		sb.write_string(ind)
		json_array_item_fmt(item, depth + 1, indent, sort_keys, lossless, mut sb)
	}
	sb.write_u8(`\n`)
	sb.write_string(close_ind)
	sb.write_u8(`]`)
}

// json_array_item_fmt renders one ARRAY-position item: in lossless mode a
// typed scalar rides the per-item `{"cx:T": …}` carrier (§0.2 — the sidecar
// keys by field name and cannot reach array positions); map-value positions
// keep the sidecar protocol via json_object_fmt.
fn json_array_item_fmt(v JsonVal, depth int, indent int, sort_keys bool, lossless bool, mut sb strings.Builder) {
	if lossless && v is JsonTyped {
		json_typed_carrier(v as JsonTyped, depth, mut sb)
		return
	}
	json_value_fmt(v, depth, indent, sort_keys, lossless, mut sb)
}

fn json_object_fmt(obj map[string]JsonVal, depth int, indent int, sort_keys bool, lossless bool, mut sb strings.Builder) {
	if obj.len == 0 {
		sb.write_string('{}')
		return
	}
	mut keys := obj.keys()
	if sort_keys {
		keys.sort()
	}
	if indent == 0 {
		sb.write_u8(`{`)
		mut first := true
		for k in keys {
			val := obj[k] or { continue }
			if !first {
				sb.write_u8(`,`)
			}
			first = false
			sb.write_string(json_str(k))
			sb.write_u8(`:`)
			json_value_fmt(val, depth + 1, indent, sort_keys, lossless, mut sb)
		}
		if lossless {
			if side := json_object_sidecar(obj, keys) {
				if !first {
					sb.write_u8(`,`)
				}
				sb.write_string('"cx:type":')
				sb.write_string(side)
			}
		}
		sb.write_u8(`}`)
		return
	}
	pad := ' '.repeat(indent)
	ind := pad.repeat(depth + 1)
	close_ind := pad.repeat(depth)
	sb.write_string('{\n')
	mut first := true
	for k in keys {
		val := obj[k] or { continue }
		if !first {
			sb.write_string(',\n')
		}
		first = false
		sb.write_string(ind)
		sb.write_string(json_str(k))
		sb.write_string(': ')
		json_value_fmt(val, depth + 1, indent, sort_keys, lossless, mut sb)
	}
	if lossless {
		if side := json_object_sidecar(obj, keys) {
			if !first {
				sb.write_string(',\n')
			}
			sb.write_string(ind)
			sb.write_string('"cx:type": ')
			sb.write_string(side)
		}
	}
	sb.write_u8(`\n`)
	sb.write_string(close_ind)
	sb.write_u8(`}`)
}

// json_object_sidecar builds the §0.2 `cx:type` sidecar object for one JSON
// object: field-name → CX type name, for every member whose value is a typed
// scalar (JsonTyped). Rendered compact inline (the spec example's shape)
// regardless of the enclosing indent mode; none when no member is typed.
fn json_object_sidecar(obj map[string]JsonVal, keys []string) ?string {
	mut pairs := []string{}
	for k in keys {
		val := obj[k] or { continue }
		if val is JsonTyped {
			pairs << '${json_str(k)}: ${json_str((val as JsonTyped).typ)}'
		}
	}
	if pairs.len == 0 {
		return none
	}
	return '{${pairs.join(', ')}}'
}

// json_typed_str renders a typed scalar's VALUE image — identical in default
// and lossless modes (§0.2: the sidecar carries the type; the value stays the
// idiomatic JSON form).
fn json_typed_str(t JsonTyped) string {
	if type_name_is_sized_numeric(t.typ) {
		return t.text // sized numerics keep their native JSON number image
	}
	if t.typ == 'atom' {
		return json_str(':' + t.text) // colon-prefixed surface form (§0.2)
	}
	if t.typ == 'bytes' {
		return json_str(bytes_hex_to_base64(t.text)) // base64 string (§2.2)
	}
	return json_str(t.text)
}

// type_name_is_sized_numeric reports whether a type NAME is one of the
// storage-precision numeric refinements (grammar.ebnf [26a]) whose runtime
// value is a plain int/float — the name itself is the only extra information.
fn type_name_is_sized_numeric(name string) bool {
	return name in ['i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32', 'u64', 'f16', 'f32', 'f64']
}

// ── bytes payload transcoding (conversions.md §0.2 bytes row, #458) ───────────
// CX stores a bytes scalar as its `0x…` hex text; the JSON / TOML / MD text
// lanes carry base64 (standard alphabet, padding kept — §2.2 "no
// padding-stripping"), YAML carries `!!binary`.

// bytes_hex_to_base64 converts a `0x…` bytes payload to its base64 image.
// A malformed payload (odd length, non-hex digit) passes through verbatim —
// emit never destroys data it cannot decode.
fn bytes_hex_to_base64(text string) string {
	raw := bytes_hex_to_raw(text) or { return text }
	return base64.encode(raw)
}

fn bytes_hex_to_raw(text string) ?[]u8 {
	mut body := text
	if body.starts_with('0x') || body.starts_with('0X') {
		body = body[2..]
	}
	if body.len % 2 != 0 {
		return none
	}
	mut raw := []u8{cap: body.len / 2}
	mut i := 0
	for i < body.len {
		hi := hex_digit_val(body[i]) // lexical.v: 0..15, or -1 if not a hex digit
		lo := hex_digit_val(body[i + 1])
		if hi < 0 || lo < 0 {
			return none
		}
		raw << u8((hi << 4) | lo)
		i += 2
	}
	return raw
}

// base64_to_bytes_hex is the import inverse: a base64 payload becomes the
// canonical `0x…` (lowercase) bytes text. none when the input is not valid
// base64 — the importer then keeps the value as a plain string.
fn base64_to_bytes_hex(b64 string) ?string {
	if b64.len == 0 {
		return none
	}
	raw := base64.decode(b64)
	if raw.len == 0 {
		return none
	}
	// Reject inputs base64.decode silently truncated / ignored: re-encode and
	// compare (padding-tolerant exactness — the emit side always pads).
	if base64.encode(raw) != b64 {
		return none
	}
	return bytes_raw_to_hex(raw)
}

// bytes_raw_to_hex is the inverse of bytes_hex_to_raw: raw octets to the
// `0x…` lower-case hex image every reader holds a bytes scalar as (the one
// in-memory form, cx-core-data#56).
pub fn bytes_raw_to_hex(raw []u8) string {
	hex_chars := '0123456789abcdef'.bytes()
	mut out := []u8{cap: 2 + raw.len * 2}
	out << `0`
	out << `x`
	for b in raw {
		out << hex_chars[(b >> 4) & 0x0F]
		out << hex_chars[b & 0x0F]
	}
	return out.bytestr()
}

pub fn emit_semantic_json_docs(docs []Document) string {
	mut sb := strings.new_builder(semantic_json_sb_cap)
	sb.write_u8(`[`)
	for i, d in docs {
		if i > 0 {
			sb.write_u8(`,`)
		}
		stream_document(d, 0, mut sb)
	}
	sb.write_u8(`]`)
	return sb.str()
}

// ── Internal JSON value type ──────────────────────────────────────────────────

type JsonVal = JsonTyped | JsonNull | bool | i64 | f64 | string | []JsonVal | map[string]JsonVal

struct JsonNull {}

// JsonTyped carries a type-bearing CX scalar through the semantic
// intermediate so each format emitter can render the per-type rows of
// spec/03-approved/core/conversions.md §0.2 (default AND lossless columns) instead of
// collapsing everything to a plain string. Generalizes the former JsonAtom
// (#444/#458):
//   typ  — the CX type NAME: atom / date / datetime / decimal / bigint /
//          duration / period / bytes, or a sized numeric name (u16 / f32 / …)
//          rescued from the element / attribute type carrier.
//   text — the canonical payload text: the atom's name WITHOUT the leading
//          `:`; bytes as the `0x…` hex form; everything else the verbatim
//          ScalarValue text.
// Renderings: JSON → idiomatic value (+ `cx:type` sidecar entry in lossless
// mode); YAML → `!!cx:T` native tag / `!!binary` / native date forms;
// TOML/MD → lossy string image (no extension protocol, §0.2).
struct JsonTyped {
	typ  string
	text string
}

fn sem_document(doc Document) JsonVal {
	// Value-model document: a single CXDM value at top level (a Map / Array /
	// Sequence / Scalar, not a named Element). JSON → CX and the other value
	// codecs produce this shape — the lossless read — so the semantic emit
	// (and YAML / TOML, which route through here) project the value directly
	// instead of dropping it as a non-Element root.
	if doc.elements.len == 1 {
		only := doc.elements[0]
		if !only.is_element() {
			return node_value_to_json(only)
		}
	}
	roots := doc.elements.filter(it.is_element())
	if roots.len == 0 { return JsonVal(JsonNull{}) }
	mut obj := map[string]JsonVal{}
	for n in roots {
		if n.is_element() {
			e := n.element()
			push_keyed(mut obj, e.name, sem_element(e))
		}
	}
	return JsonVal(obj)
}

fn sem_element(e Element) JsonVal {
	// GG8: body-position [ref @id]
	// projects to the semantic-emit `$ref` shape, matching the JSON
	// Pointer / JSON Schema convention. YAML / TOML / MD round-trip
	// through this shape (lossy direction — JSON Pointer-style refs
	// are the cross-format consensus). Documented in spec/03-approved/core/conversions.md.
	if br := e.body_ref() {
		mut ref_obj := map[string]JsonVal{}
		ref_obj['\$ref'] = JsonVal(br)
		return JsonVal(ref_obj)
	}

	// A :table element carries its rows/cols in the pooled `table`
	// (TableData), NOT in `items` (#10). Project it to a JSON array of
	// column-keyed row objects; otherwise the generic path below sees an
	// empty body and emits null. Matches CSV/canonical, which already read
	// the table payload.
	//
	// #478: an ATTRIBUTED table element keeps its attributes in the
	// semantic projection — the same object-with-`_`-body shape every
	// other attrs+body element uses below ({attr keys…, "_": rows}).
	// Dropping them only on the table shape was the same silent-loss
	// family as the parse-side bug.
	if td := e.table_opt() {
		if e.attrs.len == 0 {
			return sem_table(td)
		}
		mut tobj := map[string]JsonVal{}
		for attr in e.attrs {
			tobj[attr.name] = attr_scalar_to_json(attr)
		}
		tobj['_'] = sem_table(td)
		return JsonVal(tobj)
	}

	content := e.items.filter(
		!it.is_comment_node() && !it.is_pi_node() && !it.is_xml_decl_node()
		&& !it.is_cx_directive_node()
		&& !it.is_interpolation_node() && !it.is_eval_directive_node()
	)

	has_attrs    := e.attrs.len > 0
	has_elements := content.any(it.is_element())
	all_scalars  := content.len > 0 && content.all(it.is_scalar_node())
	has_text     := content.any(it.is_text_node() || it.is_raw_text_node()
		|| it.is_entity_ref_node() || it.is_block_content_node())
	has_collections := content.any(it.is_sequence_node() || it.is_array_node() || it.is_map_node())
	all_collections := content.len > 0
		&& content.all(it.is_sequence_node() || it.is_array_node() || it.is_map_node())

	// Pure scalars, no attrs
	if !has_attrs && all_scalars {
		if content.len == 1 {
			s := content[0].scalar_node()
			// Sized-numeric element annotation ([port::u16 8080]): the runtime
			// scalar collapses to int/float, so the precise name survives only
			// on the element's type carrier — rescue it into the typed
			// intermediate (§0.2 "sized name preserved").
			if dt := e.data_type() {
				if type_name_is_sized_numeric(dt) {
					return JsonVal(JsonTyped{ typ: dt, text: scalar_value_str(s.value) })
				}
			}
			return scalar_native(s)
		}
		return JsonVal(content.map(scalar_native(it.scalar_node())))
	}

	// Pure collection-literal body, no attrs (element body
	// is exactly the collection's JSON shape; sequence/array → JSON array,
	// map → JSON object).
	if !has_attrs && !has_elements && !has_text && all_collections {
		if content.len == 1 {
			return collection_to_json(content[0])
		}
		return JsonVal(content.map(collection_to_json(it)))
	}

	// Pure text, no attrs, no elements
	if !has_attrs && !has_elements && !has_collections && has_text {
		return JsonVal(sem_collect_text(content))
	}

	// Empty
	if !has_attrs && content.len == 0 { return JsonVal(JsonNull{}) }

	// Object
	mut obj := map[string]JsonVal{}
	for attr in e.attrs {
		obj[attr.name] = attr_scalar_to_json(attr)
	}

	if has_elements || has_collections {
		for n in content {
			match n.kind() {
				.element {
					e2 := n.element()
					push_keyed(mut obj, e2.name, sem_element(e2))
				}
				.text_node {
					tv := n.text_node().value
					if tv.trim_space().len > 0 {
						push_text(mut obj, tv)
					}
				}
				.raw_text_node   { push_text(mut obj, n.raw_text_node().value) }
				.entity_ref_node { push_text(mut obj, entity_ref_str(n.entity_ref_node().name)) }
				.scalar_node     { push_keyed(mut obj, '_', scalar_native(n.scalar_node())) }
				// mixed-content fallback: collection literals
				// alongside elements / attrs route through synthetic keys
				// (_seq / _arr / _map). Lossy at the JSON boundary by design.
				.sequence_node   { push_keyed(mut obj, '_seq', collection_to_json(n)) }
				.array_node      { push_keyed(mut obj, '_arr', collection_to_json(n)) }
				.map_node        { push_keyed(mut obj, '_map', collection_to_json(n)) }
				.iterator_node   {
					// materialize to Sequence form for the
					// semantic JSON projection. Same `_seq` key as the
					// SequenceNode arm; eval pulls before render.
					push_keyed(mut obj, '_seq',
						collection_to_json(mk_sequence_node(iterator_to_sequence(n.iterator_node()))))
				}
				.block_content_node {
					for item in n.block_content_node().items {
						if item.is_text_node() {
							iv := item.text_node().value
							if iv.trim_space().len > 0 {
								push_text(mut obj, iv)
							}
						}
					}
				}
				else {}
			}
		}
	} else if has_attrs {
		if all_scalars && content.len == 1 {
			obj['_'] = scalar_native(content[0].scalar_node())
		} else if all_collections && content.len == 1 {
			obj['_'] = collection_to_json(content[0])
		} else if has_text {
			obj['_'] = JsonVal(sem_collect_text(content))
		}
	}

	return JsonVal(obj)
}

// collection_to_json converts a SequenceNode / ArrayNode / MapNode to its
// data-shape JsonVal.
//   - SequenceNode → JSON array (parser already flattened per CXDM §1.2)
//   - ArrayNode    → JSON array (nesting preserved)
//   - MapNode      → JSON object (key stringified via canonical form)
fn collection_to_json(n Node) JsonVal {
	return match n.kind() {
		.sequence_node { JsonVal(n.sequence_node().items.map(node_value_to_json(it))) }
		.array_node    { JsonVal(n.array_node().items.map(node_value_to_json(it))) }
		.iterator_node {
			JsonVal(iterator_to_sequence(n.iterator_node()).items.map(node_value_to_json(it)))
		}
		.map_node {
			mut obj := map[string]JsonVal{}
			for entry in n.map_node().entries() {
				obj[scalar_value_str(entry.key_value)] = node_value_to_json(entry.value)
			}
			JsonVal(obj)
		}
		else { JsonVal(JsonNull{}) }
	}
}

// sem_table projects a :table element to a JSON array of row objects, each
// keyed by column name (#10). Cell values mirror scalar_val_to_json /
// collection_to_json so typed scalars and collection cells carry through.
fn sem_table(td &TableData) JsonVal {
	mut rows := []JsonVal{cap: td.rows.len}
	for row in td.rows {
		mut obj := map[string]JsonVal{}
		for i, cell in row {
			col := if i < td.cols.len { td.cols[i].name } else { '_${i}' }
			obj[col] = table_cell_to_json(cell)
		}
		rows << JsonVal(obj)
	}
	return JsonVal(rows)
}

// table_cell_to_json converts one TableCellValue to a JsonVal. Scalar
// variants map to native JSON scalars; collection cells route through
// collection_to_json (same projection as collection-literal element bodies).
fn table_cell_to_json(c TableCellValue) JsonVal {
	return match c {
		bool         { JsonVal(c as bool) }
		i64          { JsonVal(c as i64) }
		f64          { JsonVal(c as f64) }
		string       { JsonVal(c as string) }
		NullValue    { JsonVal(JsonNull{}) }
		ArrayNode    { collection_to_json(mk_array_node(c)) }
		MapNode      { collection_to_json(mk_map_node(c)) }
		SequenceNode { collection_to_json(mk_sequence_node(c)) }
	}
}

// node_value_to_json materializes a Node appearing inside a collection
// literal (item / map value) as a JsonVal. Scalars become native JSON
// scalars; nested collections recurse; elements route back through
// sem_element so the object/array hierarchy stays semantic.
fn node_value_to_json(n Node) JsonVal {
	return match n.kind() {
		.scalar_node     { scalar_native(n.scalar_node()) }
		.sequence_node   { collection_to_json(n) }
		.array_node      { collection_to_json(n) }
		.map_node        { collection_to_json(n) }
		.iterator_node   { collection_to_json(n) }
		.element         { sem_element(n.element()) }
		.text_node       { JsonVal(n.text_node().value) }
		.raw_text_node   { JsonVal(n.raw_text_node().value) }
		.entity_ref_node { JsonVal(entity_ref_str(n.entity_ref_node().name)) }
		else             { JsonVal(JsonNull{}) }
	}
}

fn push_keyed(mut obj map[string]JsonVal, key string, val JsonVal) {
	if key in obj {
		existing := obj[key] or { JsonVal(JsonNull{}) }
		if existing is []JsonVal {
			mut arr := existing as []JsonVal
			arr << val
			obj[key] = JsonVal(arr)
		} else {
			obj[key] = JsonVal([existing, val])
		}
	} else {
		obj[key] = val
	}
}

fn push_text(mut obj map[string]JsonVal, text string) {
	if '_' in obj {
		existing := obj['_'] or { JsonVal('') }
		if existing is string {
			obj['_'] = JsonVal(existing + text)
		}
	} else {
		obj['_'] = JsonVal(text)
	}
}

fn sem_collect_text(nodes []Node) string {
	mut parts := []string{}
	for n in nodes {
		match n.kind() {
			.text_node       { parts << n.text_node().value }
			.raw_text_node   { parts << n.raw_text_node().value }
			.entity_ref_node { parts << entity_ref_str(n.entity_ref_node().name) }
			.block_content_node {
				for item in n.block_content_node().items {
					if item.is_text_node() { parts << item.text_node().value }
				}
			}
			else {}
		}
	}
	return parts.join('')
}

fn scalar_val_to_json(v ScalarValue) JsonVal {
	return match v.kind() {
		.int_kind    { JsonVal(v.int_value()) }
		.float_kind  { JsonVal(v.float_value()) }
		.bool_kind   { JsonVal(v.bool_value()) }
		.null_kind   { JsonVal(JsonNull{}) }
		.string_kind { JsonVal(v.string_value()) }
	}
}

// attr_scalar_to_json projects an attribute's scalar value, honouring its
// data_type carrier (D3) so type-bearing attrs (`kind=:click`,
// `when::date=2023-01-15`, `port::u16=8080`) ride the typed intermediate
// (conversions.md §0.2 rows) rather than collapsing to plain string/number.
fn attr_scalar_to_json(a Attribute) JsonVal {
	if dt := a.data_type() {
		match dt {
			'atom', 'date', 'datetime', 'time', 'bytes', 'decimal', 'bigint', 'duration', 'period' {
				return JsonVal(JsonTyped{ typ: dt, text: scalar_value_str(a.value) })
			}
			else {
				if type_name_is_sized_numeric(dt) {
					return JsonVal(JsonTyped{ typ: dt, text: scalar_value_str(a.value) })
				}
			}
		}
	}
	return scalar_val_to_json(a.value)
}

fn entity_ref_str(name string) string {
	return match name {
		'amp'  { '&' }
		'lt'   { '<' }
		'gt'   { '>' }
		'apos' { "'" }
		'quot' { '"' }
		else   { '&${name};' }
	}
}

fn scalar_native(s ScalarNode) JsonVal {
	// Type-bearing scalar kinds (conversions.md §0.2 rows): their plain
	// payload alone loses the CX type, so they ride the JsonTyped carrier and
	// each format emitter renders its own row (atom tag / sidecar entry /
	// native date / …) instead of a bare string.
	match s.data_type {
		.atom_type, .date_type, .datetime_type, .time_type, .bytes_type, .decimal_type,
		.bigint_type, .duration_type, .period_type {
			if s.value.is_string() {
				return JsonVal(JsonTyped{ typ: scalar_type_name(s.data_type), text: s.value.string_value() })
			}
		}
		else {}
	}
	return match s.value.kind() {
		.int_kind    { JsonVal(s.value.int_value()) }
		.float_kind  { JsonVal(s.value.float_value()) }
		.bool_kind   { JsonVal(s.value.bool_value()) }
		.null_kind   { JsonVal(JsonNull{}) }
		.string_kind { JsonVal(s.value.string_value()) }
	}
}

// ── JSON value serialization ──────────────────────────────────────────────────

fn json_value_pretty(v JsonVal, depth int, lossless bool, mut sb strings.Builder) {
	match v {
		JsonNull    { sb.write_string('null') }
		JsonTyped   { sb.write_string(json_typed_str(v as JsonTyped)) }
		bool        { sb.write_string(if v as bool { 'true' } else { 'false' }) }
		i64         { sb.write_string((v as i64).str()) }
		f64         { sb.write_string(format_float(v as f64)) }
		string      { sb.write_string(json_str(v as string)) }
		[]JsonVal   { json_array_pretty(v as []JsonVal, depth, lossless, mut sb) }
		map[string]JsonVal { json_object_pretty(v as map[string]JsonVal, depth, lossless, mut sb) }
	}
}

fn json_array_pretty(arr []JsonVal, depth int, lossless bool, mut sb strings.Builder) {
	if arr.len == 0 {
		sb.write_string('[]')
		return
	}
	ind := '  '.repeat(depth + 1)
	close_ind := '  '.repeat(depth)
	sb.write_string('[\n')
	for i, item in arr {
		if i > 0 {
			sb.write_string(',\n')
		}
		sb.write_string(ind)
		json_array_item_pretty(item, depth + 1, lossless, mut sb)
	}
	sb.write_u8(`\n`)
	sb.write_string(close_ind)
	sb.write_u8(`]`)
}

// json_array_item_pretty — see json_array_item_fmt: array-position typed
// scalars ride the per-item carrier in lossless mode.
fn json_array_item_pretty(v JsonVal, depth int, lossless bool, mut sb strings.Builder) {
	if lossless && v is JsonTyped {
		json_typed_carrier(v as JsonTyped, depth, mut sb)
		return
	}
	json_value_pretty(v, depth, lossless, mut sb)
}

fn json_object_pretty(obj map[string]JsonVal, depth int, lossless bool, mut sb strings.Builder) {
	if obj.len == 0 {
		sb.write_string('{}')
		return
	}
	ind := '  '.repeat(depth + 1)
	close_ind := '  '.repeat(depth)
	sb.write_string('{\n')
	mut first := true
	for k, vv in obj {
		if !first {
			sb.write_string(',\n')
		}
		first = false
		sb.write_string(ind)
		sb.write_string(json_str(k))
		sb.write_string(': ')
		json_value_pretty(vv, depth + 1, lossless, mut sb)
	}
	if lossless {
		if side := json_object_sidecar(obj, obj.keys()) {
			if !first {
				sb.write_string(',\n')
			}
			sb.write_string(ind)
			sb.write_string('"cx:type": ')
			sb.write_string(side)
		}
	}
	sb.write_u8(`\n`)
	sb.write_string(close_ind)
	sb.write_u8(`}`)
}

// ── Lossless structure encoding: the `$tag` envelope (conversions.md §2.2.1, #475) ──
//
// The reserved envelope key set. An importer-side object is an envelope only
// when `$tag` is present AND every key is from this set (parser_lossless.v);
// the emitter writes keys in exactly this order.
pub const lossless_envelope_keys = ['\$tag', '\$anchor', '\$merge', '\$id', '\$type', '\$ref',
	'\$attrs', '\$attr-types', '\$children', '\$cols', '\$rows']

// lossless_escape_key hides a user map key / attribute name that would look
// reserved on re-import (leading `$` or `cx:`) behind the `cx:k:` escape
// prefix (§2.2.1 non-collision rule). Import strips one prefix,
// unconditionally (ll_unescape_key).
fn lossless_escape_key(k string) string {
	if k.starts_with('$') || k.starts_with('cx:') {
		return 'cx:k:${k}'
	}
	return k
}

// ll_single builds a reserved single-key carrier object ({"cx:seq": …},
// {"cx:raw": …}, {"cx:entity": …}).
fn ll_single(key string, val JsonVal) JsonVal {
	mut obj := map[string]JsonVal{}
	obj[key] = val
	return JsonVal(obj)
}

// sem_document_lossless projects a Document for the lossless lanes: a single
// element root becomes the `$tag` envelope; a value-model root keeps the
// §2.2/§4.1 value projection (with the lossless map/array rules); multiple
// roots wrap in the reserved `$doc` array.
fn sem_document_lossless(doc Document) JsonVal {
	roots := doc.elements.filter(!it.is_comment_node() && !it.is_pi_node()
		&& !it.is_xml_decl_node()
		&& !it.is_cx_directive_node() && !it.is_interpolation_node()
		&& !it.is_eval_directive_node()
		&& !it.is_match_node() && !it.is_modify_node())
	if roots.len == 0 {
		return JsonVal(JsonNull{})
	}
	if roots.len == 1 {
		return node_value_ll(roots[0])
	}
	mut obj := map[string]JsonVal{}
	obj['\$doc'] = JsonVal(roots.map(node_value_ll(it)))
	return JsonVal(obj)
}

// sem_element_envelope emits one Element as its `$tag` envelope (§2.2.1).
fn sem_element_envelope(e Element) JsonVal {
	mut env := map[string]JsonVal{}
	env['\$tag'] = JsonVal(e.name)
	if a := e.anchor() {
		env['\$anchor'] = JsonVal(a)
	}
	if m := e.merge() {
		env['\$merge'] = JsonVal(m)
	}
	if id := e.id() {
		env['\$id'] = JsonVal(id)
	}
	if dt := e.data_type() {
		env['\$type'] = JsonVal(dt)
	}
	if br := e.body_ref() {
		env['\$ref'] = JsonVal(br)
	}
	if e.attrs.len > 0 {
		mut attrs := map[string]JsonVal{}
		mut atypes := map[string]JsonVal{}
		for a in e.attrs {
			key := lossless_escape_key(a.name)
			if a.is_ref {
				// reference attr (`assigned=@u-1`): bare id + `ref` pseudo-type
				attrs[key] = JsonVal(scalar_value_str(a.value))
				atypes[key] = JsonVal('ref')
				continue
			}
			if adt := a.data_type() {
				if tn := envelope_attr_type_entry(adt) {
					attrs[key] = envelope_attr_payload(adt, a.value)
					atypes[key] = JsonVal(tn)
					continue
				}
			}
			// base kinds ride JSON-native values; no `name=string` pin is
			// needed — JSON strings are typed natively (§2.2.1)
			attrs[key] = scalar_val_to_json(a.value)
		}
		env['\$attrs'] = JsonVal(attrs)
		if atypes.len > 0 {
			env['\$attr-types'] = JsonVal(atypes)
		}
	}
	if td := e.table_opt() {
		mut cols := []JsonVal{cap: td.cols.len}
		for c in td.cols {
			tok := if c.type_name == '' { c.name } else { '${c.name}::${c.type_name}' }
			cols << JsonVal(tok)
		}
		env['\$cols'] = JsonVal(cols)
		if td.rows.len > 0 {
			mut rows := []JsonVal{cap: td.rows.len}
			for row in td.rows {
				rows << JsonVal(row.map(table_cell_ll(it)))
			}
			env['\$rows'] = JsonVal(rows)
		}
	}
	mut children := []JsonVal{}
	for n in e.items {
		envelope_child_ll(n, mut children)
	}
	if children.len > 0 {
		env['\$children'] = JsonVal(children)
	}
	return JsonVal(env)
}

// envelope_attr_type_entry names the `$attr-types` entry for an attribute's
// ascribed type — exactly the types the JSON-native value image cannot carry
// (mirrors XML's cx:attr-types, D3). none for the JSON-native base kinds.
fn envelope_attr_type_entry(dt string) ?string {
	match dt {
		'atom', 'date', 'datetime', 'time', 'bytes', 'decimal', 'bigint', 'duration', 'period' {
			return dt
		}
		else {
			if type_name_is_sized_numeric(dt) {
				return dt
			}
			return none // int / float / bool / null / string — JSON-native
		}
	}
}

// envelope_attr_payload renders a typed attribute's idiomatic value image:
// sized numerics ride the native number, bytes ride base64, everything else
// the verbatim payload text (atom = bare name; canonical stores it bare).
fn envelope_attr_payload(dt string, v ScalarValue) JsonVal {
	if type_name_is_sized_numeric(dt) {
		return scalar_val_to_json(v)
	}
	if dt == 'bytes' {
		return JsonVal(bytes_hex_to_base64(scalar_value_str(v)))
	}
	return JsonVal(scalar_value_str(v))
}

// envelope_child_ll appends the lossless image(s) of one body item to the
// `$children` array (§2.2.1 items table). Comments / PIs / declarations /
// program directives are outside the lossless domain and drop; BlockContent
// dissolves into its runs (the strict-canonical reading).
fn envelope_child_ll(n Node, mut out []JsonVal) {
	match n.kind() {
		.element {
			out << sem_element_envelope(n.element())
		}
		.text_node {
			// I1 W-6 + companion (owner-ruled): every string is a value and
			// crosses the wire — empty AND whitespace-only included. XML
			// layout whitespace no longer reaches the tree (stripped at
			// import), so there is nothing left to filter here.
			out << JsonVal(n.text_node().value)
		}
		.scalar_node {
			out << scalar_native(n.scalar_node()) // typed kinds ride JsonTyped → carrier / tag
		}
		.raw_text_node {
			out << ll_single('cx:raw', JsonVal(n.raw_text_node().value))
		}
		.entity_ref_node {
			out << ll_single('cx:entity', JsonVal(n.entity_ref_node().name))
		}
		.sequence_node {
			out << ll_single('cx:seq', JsonVal(n.sequence_node().items.map(node_value_ll(it))))
		}
		.iterator_node {
			out << ll_single('cx:seq',
				JsonVal(iterator_to_sequence(n.iterator_node()).items.map(node_value_ll(it))))
		}
		.array_node {
			out << JsonVal(n.array_node().items.map(node_value_ll(it)))
		}
		.map_node {
			out << map_node_ll(n.map_node())
		}
		.block_content_node {
			for item in n.block_content_node().items {
				envelope_child_ll(item, mut out)
			}
		}
		else {}
	}
}

// node_value_ll is the lossless twin of node_value_to_json: values inside
// collections / at the document root. Elements route to the envelope,
// sequence-as-item / raw / entity take their reserved carriers, maps apply
// key escaping + the `cx:key-type` sidecar.
fn node_value_ll(n Node) JsonVal {
	return match n.kind() {
		.scalar_node   { scalar_native(n.scalar_node()) }
		.array_node    { JsonVal(n.array_node().items.map(node_value_ll(it))) }
		.sequence_node { ll_single('cx:seq', JsonVal(n.sequence_node().items.map(node_value_ll(it)))) }
		.iterator_node {
			ll_single('cx:seq',
				JsonVal(iterator_to_sequence(n.iterator_node()).items.map(node_value_ll(it))))
		}
		.map_node      { map_node_ll(n.map_node()) }
		.element       { sem_element_envelope(n.element()) }
		.text_node     { JsonVal(n.text_node().value) }
		.raw_text_node { ll_single('cx:raw', JsonVal(n.raw_text_node().value)) }
		.entity_ref_node { ll_single('cx:entity', JsonVal(n.entity_ref_node().name)) }
		else           { JsonVal(JsonNull{}) }
	}
}

// map_node_ll projects a MapNode for the lossless lanes: entry order kept,
// reserved-looking keys escaped, non-string keys recorded in the
// `cx:key-type` sidecar (§0.2).
fn map_node_ll(n MapNode) JsonVal {
	mut obj := map[string]JsonVal{}
	mut ktypes := map[string]JsonVal{}
	mut decls := map[string]JsonVal{}
	for entry in n.entries() {
		kstr := scalar_value_str(entry.key_value)
		key := lossless_escape_key(kstr)
		if entry.key_type != .string_type {
			ktypes[key] = JsonVal(entry.key_kind())
		}
		// RULED: MSS-4 (#917): a declaration-only entry keeps its slot as
		// JSON null (order preserved) and records its kind in the `cx:decl`
		// sidecar — the sidecar is what distinguishes declared-ABSENT from
		// a genuine null value on the way back.
		if entry.decl_kind() != '' {
			decls[key] = JsonVal(entry.decl_kind())
			obj[key] = JsonVal(JsonNull{})
			continue
		}
		obj[key] = node_value_ll(entry.value)
	}
	if ktypes.len > 0 {
		obj['cx:key-type'] = JsonVal(ktypes)
	}
	if decls.len > 0 {
		obj['cx:decl'] = JsonVal(decls)
	}
	return JsonVal(obj)
}

// table_cell_ll projects one table cell for the lossless lanes. The scalar
// kinds are all JSON-native (a JSON string cell is unambiguous — §2.2.1);
// collection cells recurse through the lossless value projector.
fn table_cell_ll(c TableCellValue) JsonVal {
	return match c {
		bool         { JsonVal(c as bool) }
		i64          { JsonVal(c as i64) }
		f64          { JsonVal(c as f64) }
		string       { JsonVal(c as string) }
		NullValue    { JsonVal(JsonNull{}) }
		ArrayNode    { node_value_ll(mk_array_node(c)) }
		MapNode      { node_value_ll(mk_map_node(c)) }
		SequenceNode { node_value_ll(mk_sequence_node(c)) }
	}
}

// json_typed_carrier renders one typed scalar as its per-item carrier object
// `{"cx:T": payload}` (§0.2 array-position carrier): sized numerics ride the
// native number, bytes ride base64, atoms ride the bare name (the key names
// the type), everything else the verbatim payload text.
fn json_typed_carrier(t JsonTyped, depth int, mut sb strings.Builder) {
	payload := if type_name_is_sized_numeric(t.typ) {
		t.text
	} else if t.typ == 'bytes' {
		json_str(bytes_hex_to_base64(t.text))
	} else {
		json_str(t.text)
	}
	sb.write_string('{"cx:')
	sb.write_string(t.typ)
	sb.write_string('": ')
	sb.write_string(payload)
	sb.write_u8(`}`)
}

// ── Streaming default lane (#1242 phase 2) ────────────────────────────────────
//
// Phase 1 removed the per-level string copies; what remained was the
// INTERMEDIATE VALUE TREE. `sem_document` / `sem_element` /
// `collection_to_json` / `sem_table` built a complete second document out of
// V maps, arrays and boxed JsonVal scalars, held live in full, and only then
// did the (already streaming) formatter walk it. On the 19 MB / 300k-record
// corpus that intermediate — not the output — was the 1.2 GB peak.
//
// The DEFAULT lane (`emit_semantic_json` / `emit_semantic_json_docs`, i.e.
// `--to=json` without `--lossless`) now walks the CX Document itself and
// writes JSON straight into the builder. Nothing between the AST and the
// bytes is materialized except:
//
//   • a per-object `[]string` of keys plus, when and only when a key actually
//     repeats, a two-`[]int` reshuffle plan (`key_dup_plan`) — the V map's
//     "first occurrence holds the POSITION, last occurrence holds the VALUE"
//     rule that a straight walk would otherwise get wrong;
//   • a per-element `[]SemSlot` index for the generic object shape, which is
//     what reproduces `push_keyed` / `push_text` merging (below).
//
// Both are bounded by ONE element's child count and die with it.
//
// The lossless lane, `emit_semantic_json_opts` (indent / sort_keys) and the
// YAML / TOML emitters keep routing through `sem_document` — they are not on
// the hot path and their JsonVal shapes (the `cx:type` sidecar needs to see a
// whole object's members before it can write any of them) are cheaper to keep
// than to re-derive.
//
// BYTE EQUIVALENCE is the whole contract, so the notes below record the
// non-obvious behaviors of the map/JsonVal model that the walk reproduces
// deliberately rather than tidies away.

// ── indentation and string escaping ───────────────────────────────────────────

// stream_indent writes the pretty lane's 2-space unit `depth` times.
// json_object_pretty / json_array_pretty built `'  '.repeat(depth)` fresh at
// every level; the bytes are the same and this allocates nothing.
fn stream_indent(depth int, mut sb strings.Builder) {
	// One memset. json_object_pretty amortized its `repeat` over an object's
	// members; a per-member loop of 2-byte writes would have cost a DEEP
	// document more than the string it replaced (a 90-level nesting spends
	// most of its bytes on indentation).
	sb.write_repeated_rune(` `, depth * 2)
}

// stream_json_str is json_str writing into the caller's builder. Same escape
// table, byte for byte; it also indexes the string instead of calling
// `.bytes()`, which allocated a full copy of every string the emit touched.
fn stream_json_str(s string, mut sb strings.Builder) {
	sb.write_u8(`"`)
	for i in 0 .. s.len {
		b := s[i]
		match b {
			`"` { sb.write_string('\\"') }
			`\\` { sb.write_string('\\\\') }
			`\n` { sb.write_string('\\n') }
			`\r` { sb.write_string('\\r') }
			`\t` { sb.write_string('\\t') }
			else {
				if b < 0x20 {
					sb.write_string('\\u${b:04x}')
				} else {
					sb.write_u8(b)
				}
			}
		}
	}
	sb.write_u8(`"`)
}

// ── scalars ───────────────────────────────────────────────────────────────────

// stream_scalar_value is scalar_val_to_json + json_value_pretty fused.
fn stream_scalar_value(v ScalarValue, mut sb strings.Builder) {
	match v.kind() {
		// write_decimal is `i64.str()`'s bytes without the intermediate string
		// (it handles min_i64 by wrapping negation, as `.str()` does).
		.int_kind    { sb.write_decimal(v.int_value()) }
		.float_kind  { sb.write_string(format_float(v.float_value())) }
		.bool_kind   { sb.write_string(if v.bool_value() { 'true' } else { 'false' }) }
		.null_kind   { sb.write_string('null') }
		.string_kind { stream_json_str(v.string_value(), mut sb) }
	}
}

// stream_typed is json_typed_str writing into the builder.
fn stream_typed(typ string, text string, mut sb strings.Builder) {
	if type_name_is_sized_numeric(typ) {
		sb.write_string(text)
		return
	}
	if typ == 'atom' {
		stream_json_str(':' + text, mut sb)
		return
	}
	if typ == 'bytes' {
		stream_json_str(bytes_hex_to_base64(text), mut sb)
		return
	}
	stream_json_str(text, mut sb)
}

// stream_scalar_native is scalar_native + json_value_pretty fused.
fn stream_scalar_native(s ScalarNode, mut sb strings.Builder) {
	match s.data_type {
		.atom_type, .date_type, .datetime_type, .time_type, .bytes_type, .decimal_type,
		.bigint_type, .duration_type, .period_type {
			if s.value.is_string() {
				stream_typed(scalar_type_name(s.data_type), s.value.string_value(), mut sb)
				return
			}
		}
		else {}
	}
	stream_scalar_value(s.value, mut sb)
}

// scalar_native_is_string reports whether scalar_native would have produced a
// plain `string` JsonVal (NOT a JsonTyped) — the predicate push_text needs to
// decide whether it may concatenate onto an existing `_`.
fn scalar_native_is_string(s ScalarNode) bool {
	match s.data_type {
		.atom_type, .date_type, .datetime_type, .time_type, .bytes_type, .decimal_type,
		.bigint_type, .duration_type, .period_type {
			if s.value.is_string() {
				return false
			}
		}
		else {}
	}
	return s.value.kind() == .string_kind
}

// stream_attr_value is attr_scalar_to_json + json_value_pretty fused.
fn stream_attr_value(a Attribute, mut sb strings.Builder) {
	if dt := a.data_type() {
		match dt {
			'atom', 'date', 'datetime', 'time', 'bytes', 'decimal', 'bigint', 'duration', 'period' {
				stream_typed(dt, scalar_value_str(a.value), mut sb)
				return
			}
			else {
				if type_name_is_sized_numeric(dt) {
					stream_typed(dt, scalar_value_str(a.value), mut sb)
					return
				}
			}
		}
	}
	stream_scalar_value(a.value, mut sb)
}

// attr_value_is_string — the attribute form of scalar_native_is_string.
fn attr_value_is_string(a Attribute) bool {
	if dt := a.data_type() {
		match dt {
			'atom', 'date', 'datetime', 'time', 'bytes', 'decimal', 'bigint', 'duration', 'period' {
				return false
			}
			else {
				if type_name_is_sized_numeric(dt) {
					return false
				}
			}
		}
	}
	return a.value.kind() == .string_kind
}

// ── duplicate-key reshuffling ─────────────────────────────────────────────────

// key_dup_plan reproduces what a V map did to a key list that repeats: the
// FIRST occurrence of a key fixes its position in iteration order, the LAST
// assignment to it wins the value. A straight walk would emit the key twice.
//
// Returns `order` (entry index per emitted member, in emission order) and
// `last` (the entry index whose VALUE that member takes). Two EMPTY slices
// mean every key is distinct — the caller then streams the list as it stands
// and this costs nothing. Small lists take an allocation-free scan; only a
// wide object (or one with a real duplicate) pays for the map.
fn key_dup_plan(keys []string) ([]int, []int) {
	if keys.len < 2 {
		return []int{}, []int{}
	}
	if keys.len <= 32 {
		mut dup := false
		outer: for i in 1 .. keys.len {
			for j in 0 .. i {
				if keys[j] == keys[i] {
					dup = true
					break outer
				}
			}
		}
		if !dup {
			return []int{}, []int{}
		}
	}
	mut seen := map[string]int{}
	mut order := []int{cap: keys.len}
	mut last := []int{cap: keys.len}
	for i, k in keys {
		if k in seen {
			last[seen[k]] = i
		} else {
			seen[k] = order.len
			order << i
			last << i
		}
	}
	if order.len == keys.len {
		return []int{}, []int{}
	}
	return order, last
}

// ── element shape classification ──────────────────────────────────────────────

// SemShape names the branch sem_element would have taken. Classifying once
// lets the walk (a) emit the shape and (b) answer "would this element's value
// have been a JSON array / a plain string?" — the two questions push_keyed and
// push_text ask about a value they are merging INTO.
enum SemShape {
	ref_obj    // body-position [ref @id] → {"$ref": …}
	table_rows // :table, no attrs → array of row objects
	table_obj  // :table with attrs → {attrs…, "_": rows}
	scalar_one // single scalar body
	scalar_arr // ≥2 scalar bodies → array
	coll_one   // single collection literal → that collection's shape
	coll_arr   // ≥2 collection literals → array
	text_str   // text-only body → string
	null_val   // empty, no attrs → null
	object     // the generic attrs/children object
}

struct SemClass {
	shape           SemShape
	body_ref        string
	td              &TableData = unsafe { nil }
	content         []Node
	has_attrs       bool
	has_elements    bool
	has_collections bool
	all_scalars     bool
	all_collections bool
	has_text        bool
}

// sem_classify mirrors sem_element's branch ladder exactly, in order.
fn sem_classify(e &Element) SemClass {
	if br := e.body_ref() {
		return SemClass{ shape: .ref_obj, body_ref: br }
	}
	if td := e.table_opt() {
		return SemClass{
			shape: if e.attrs.len == 0 { SemShape.table_rows } else { SemShape.table_obj }
			td:    td
		}
	}
	content := e.items.filter(
		!it.is_comment_node() && !it.is_pi_node() && !it.is_xml_decl_node()
		&& !it.is_cx_directive_node()
		&& !it.is_interpolation_node() && !it.is_eval_directive_node()
	)
	has_attrs    := e.attrs.len > 0
	has_elements := content.any(it.is_element())
	all_scalars  := content.len > 0 && content.all(it.is_scalar_node())
	has_text     := content.any(it.is_text_node() || it.is_raw_text_node()
		|| it.is_entity_ref_node() || it.is_block_content_node())
	has_collections := content.any(it.is_sequence_node() || it.is_array_node() || it.is_map_node())
	all_collections := content.len > 0
		&& content.all(it.is_sequence_node() || it.is_array_node() || it.is_map_node())

	mut shape := SemShape.object
	if !has_attrs && all_scalars {
		shape = if content.len == 1 { SemShape.scalar_one } else { SemShape.scalar_arr }
	} else if !has_attrs && !has_elements && !has_text && all_collections {
		shape = if content.len == 1 { SemShape.coll_one } else { SemShape.coll_arr }
	} else if !has_attrs && !has_elements && !has_collections && has_text {
		shape = .text_str
	} else if !has_attrs && content.len == 0 {
		shape = .null_val
	}
	return SemClass{
		shape:           shape
		content:         content
		has_attrs:       has_attrs
		has_elements:    has_elements
		has_collections: has_collections
		all_scalars:     all_scalars
		all_collections: all_collections
		has_text:        has_text
	}
}

// sem_class_is_array — would sem_element have returned a []JsonVal?
fn sem_class_is_array(c SemClass) bool {
	match c.shape {
		.table_rows, .scalar_arr, .coll_arr {
			return true
		}
		.coll_one {
			k := c.content[0].kind()
			return k == .sequence_node || k == .array_node || k == .iterator_node
		}
		else {
			return false
		}
	}
}

// ── the merged-key index (push_keyed / push_text) ─────────────────────────────
//
// A CX element's children are a LIST; the semantic object is a MAP. push_keyed
// and push_text reconciled the two with three behaviors that are invisible in
// the output but decide its bytes, and the slot model below reproduces each:
//
//   1. A repeated child name collapses to ONE key whose value is an array —
//      but push_keyed appended to an existing []JsonVal rather than nesting.
//      So when the FIRST child's own value is already an array (`[xs 1 2]`),
//      the second child is appended INTO it: `[1, 2, second]`, not
//      `[[1, 2], second]`. That is `flatten_first`.
//   2. push_text only concatenates when the current `_` is a plain string. A
//      `_` already holding a number, an object or an array SILENTLY DROPS the
//      text. `_` is reachable three ways — a scalar child, an attribute
//      literally named `_`, and a child element named `_` — so this is not
//      hypothetical.
//   3. Attributes are ASSIGNED (last wins, first position), children are
//      PUSHED (merged). An attribute and a child can collide on one key.

enum SemItemSrc {
	element // node → the element projection
	scalar  // node → scalar_native
	coll    // node → collection_to_json (sequence / array / map / iterator)
	text    // a literal string (text run, entity, accumulated `_`)
	attr    // attrs[aidx]
}

struct SemItem {
	src  SemItemSrc
	node Node
	text string
	aidx int
}

// SemSlot is one key of the object under construction. `first` is inline —
// the overwhelmingly common single-value key allocates nothing; `rest` only
// materializes when a key genuinely repeats.
struct SemSlot {
mut:
	key           string
	first         SemItem
	rest          []SemItem
	merged        bool
	flatten_first bool
}

// sem_item_is_array answers push_keyed's question about the value already in
// a slot, without building it.
fn sem_item_is_array(item SemItem) bool {
	match item.src {
		.element {
			return sem_class_is_array(sem_classify(item.node.element()))
		}
		.coll {
			k := item.node.kind()
			return k == .sequence_node || k == .array_node || k == .iterator_node
		}
		else {
			return false
		}
	}
}

// sem_item_is_string answers push_text's question: is the value currently at
// `_` a plain JSON string, so that this text may be concatenated onto it?
fn sem_item_is_string(item SemItem, attrs []Attribute) bool {
	match item.src {
		.text {
			return true
		}
		.attr {
			return attr_value_is_string(attrs[item.aidx])
		}
		.scalar {
			return scalar_native_is_string(item.node.scalar_node())
		}
		.element {
			el := item.node.element()
			c := sem_classify(el)
			match c.shape {
				.text_str {
					return true
				}
				.scalar_one {
					if dt := el.data_type() {
						if type_name_is_sized_numeric(dt) {
							return false
						}
					}
					return scalar_native_is_string(c.content[0].scalar_node())
				}
				else {
					return false
				}
			}
		}
		.coll {
			return false
		}
	}
}

// sem_item_string materializes the string sem_item_is_string just approved —
// a leaf, never a subtree.
fn sem_item_string(item SemItem, attrs []Attribute) string {
	match item.src {
		.text   { return item.text }
		.attr   { return attrs[item.aidx].value.string_value() }
		.scalar { return item.node.scalar_node().value.string_value() }
		.element {
			c := sem_classify(item.node.element())
			if c.shape == .text_str {
				return sem_collect_text(c.content)
			}
			return c.content[0].scalar_node().value.string_value()
		}
		.coll { return '' }
	}
}

fn sem_slot_assign(mut slots []SemSlot, mut idx map[string]int, key string, item SemItem) {
	if key in idx {
		p := idx[key]
		slots[p].first = item
		slots[p].rest = []SemItem{}
		slots[p].merged = false
		slots[p].flatten_first = false
	} else {
		idx[key] = slots.len
		slots << SemSlot{ key: key, first: item }
	}
}

fn sem_slot_push_keyed(mut slots []SemSlot, mut idx map[string]int, key string, item SemItem) {
	if key in idx {
		p := idx[key]
		if !slots[p].merged {
			slots[p].flatten_first = sem_item_is_array(slots[p].first)
			slots[p].merged = true
		}
		slots[p].rest << item
	} else {
		idx[key] = slots.len
		slots << SemSlot{ key: key, first: item }
	}
}

fn sem_slot_push_text(mut slots []SemSlot, mut idx map[string]int, attrs []Attribute, text string) {
	if '_' in idx {
		p := idx['_']
		if slots[p].merged {
			return // `_` is an array — push_text dropped the text
		}
		if !sem_item_is_string(slots[p].first, attrs) {
			return // `_` is not a string — push_text dropped the text
		}
		cur := sem_item_string(slots[p].first, attrs)
		slots[p].first = SemItem{ src: .text, text: cur + text }
	} else {
		idx['_'] = slots.len
		slots << SemSlot{ key: '_', first: SemItem{ src: .text, text: text } }
	}
}

// ── array-position bookkeeping ────────────────────────────────────────────────

// stream_array_sep writes the separator + indent before one array element.
// `wrote_any` threads across a SPLICE (flatten_first), where the elements of
// one value and the following values share a single array.
fn stream_array_sep(depth int, wrote_any bool, mut sb strings.Builder) bool {
	if wrote_any {
		sb.write_string(',\n')
	}
	stream_indent(depth + 1, mut sb)
	return true
}

// ── the walk ──────────────────────────────────────────────────────────────────

fn stream_document(doc Document, depth int, mut sb strings.Builder) {
	// Value-model document: one non-Element root projects directly.
	if doc.elements.len == 1 && !doc.elements[0].is_element() {
		stream_node_value(doc.elements[0], depth, mut sb)
		return
	}
	mut roots := 0
	for n in doc.elements {
		if n.is_element() {
			roots++
		}
	}
	if roots == 0 {
		sb.write_string('null')
		return
	}
	mut slots := []SemSlot{}
	mut idx := map[string]int{}
	for n in doc.elements {
		if n.is_element() {
			sem_slot_push_keyed(mut slots, mut idx, n.element_head().name, SemItem{ src: .element, node: n })
		}
	}
	stream_slots_object(slots, []Attribute{}, depth, mut sb)
}

fn stream_slots_object(slots []SemSlot, attrs []Attribute, depth int, mut sb strings.Builder) {
	if slots.len == 0 {
		sb.write_string('{}')
		return
	}
	sb.write_string('{\n')
	for i, slot in slots {
		if i > 0 {
			sb.write_string(',\n')
		}
		stream_indent(depth + 1, mut sb)
		stream_json_str(slot.key, mut sb)
		sb.write_string(': ')
		stream_slot(slot, attrs, depth + 1, mut sb)
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`}`)
}

fn stream_slot(slot SemSlot, attrs []Attribute, depth int, mut sb strings.Builder) {
	if !slot.merged {
		stream_item(slot.first, attrs, depth, mut sb)
		return
	}
	// A merged key is always ≥2 pushes, so the array is never empty even when
	// the spliced first value contributed nothing.
	sb.write_string('[\n')
	mut wrote_any := false
	if slot.flatten_first {
		wrote_any = stream_item_array_items(slot.first, depth, wrote_any, mut sb)
	} else {
		wrote_any = stream_array_sep(depth, wrote_any, mut sb)
		stream_item(slot.first, attrs, depth + 1, mut sb)
	}
	for item in slot.rest {
		wrote_any = stream_array_sep(depth, wrote_any, mut sb)
		stream_item(item, attrs, depth + 1, mut sb)
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`]`)
}

fn stream_item(item SemItem, attrs []Attribute, depth int, mut sb strings.Builder) {
	match item.src {
		.element { stream_element(item.node.element(), depth, mut sb) }
		.scalar  { stream_scalar_native(item.node.scalar_node(), mut sb) }
		.coll    { stream_collection(item.node, depth, mut sb) }
		.text    { stream_json_str(item.text, mut sb) }
		.attr    { stream_attr_value(attrs[item.aidx], mut sb) }
	}
}

// stream_item_array_items writes the ELEMENTS of an array-valued item into an
// array the caller already opened — push_keyed's append-into-the-existing-array
// behavior (note 1 above).
fn stream_item_array_items(item SemItem, depth int, wrote_any_in bool, mut sb strings.Builder) bool {
	mut wrote_any := wrote_any_in
	match item.src {
		.element {
			c := sem_classify(item.node.element())
			match c.shape {
				.table_rows {
					wrote_any = stream_table_rows(c.td, depth, wrote_any, mut sb)
				}
				.scalar_arr {
					for n in c.content {
						wrote_any = stream_array_sep(depth, wrote_any, mut sb)
						stream_scalar_native(n.scalar_node(), mut sb)
					}
				}
				.coll_arr {
					for n in c.content {
						wrote_any = stream_array_sep(depth, wrote_any, mut sb)
						stream_collection(n, depth + 1, mut sb)
					}
				}
				.coll_one {
					wrote_any = stream_collection_items(c.content[0], depth, wrote_any, mut sb)
				}
				else {}
			}
		}
		.coll {
			wrote_any = stream_collection_items(item.node, depth, wrote_any, mut sb)
		}
		else {}
	}
	return wrote_any
}

fn stream_collection_items(n Node, depth int, wrote_any_in bool, mut sb strings.Builder) bool {
	mut wrote_any := wrote_any_in
	items := match n.kind() {
		.sequence_node { n.sequence_node().items }
		.array_node    { n.array_node().items }
		.iterator_node { iterator_to_sequence(n.iterator_node()).items }
		else           { []Node{} }
	}
	for it in items {
		wrote_any = stream_array_sep(depth, wrote_any, mut sb)
		stream_node_value(it, depth + 1, mut sb)
	}
	return wrote_any
}

// ── collections ───────────────────────────────────────────────────────────────

fn stream_collection(n Node, depth int, mut sb strings.Builder) {
	match n.kind() {
		.sequence_node { stream_node_array(n.sequence_node().items, depth, mut sb) }
		.array_node    { stream_node_array(n.array_node().items, depth, mut sb) }
		.iterator_node { stream_node_array(iterator_to_sequence(n.iterator_node()).items, depth, mut sb) }
		.map_node {
			// a shaped map is written from its shape's keys and its values in
			// place (cx-private#1925): map_node() builds an entry view per call
			sh := n.map_shape_or_nil()
			if !isnil(sh) {
				stream_shaped_map(sh.keys, n.map_shaped_vals(), depth, mut sb)
			} else {
				stream_map_node(n.map_node(), depth, mut sb)
			}
		}
		else           { sb.write_string('null') }
	}
}

// stream_shaped_map is stream_map_node for a shaped map: the same key images,
// the same duplicate plan, each value read from `vals` at the key's position.
fn stream_shaped_map(keyents []MapEntry, vals []Node, depth int, mut sb strings.Builder) {
	if vals.len == 0 {
		sb.write_string('{}')
		return
	}
	mut keys := []string{cap: vals.len}
	for k in keyents {
		keys << scalar_value_str(k.key_value)
	}
	order, last := key_dup_plan(keys)
	sb.write_string('{\n')
	if order.len == 0 {
		for i, k in keys {
			if i > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(k, mut sb)
			sb.write_string(': ')
			stream_node_value(vals[i], depth + 1, mut sb)
		}
	} else {
		for j in 0 .. order.len {
			if j > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(keys[order[j]], mut sb)
			sb.write_string(': ')
			stream_node_value(vals[last[j]], depth + 1, mut sb)
		}
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`}`)
}

fn stream_node_array(items []Node, depth int, mut sb strings.Builder) {
	if items.len == 0 {
		sb.write_string('[]')
		return
	}
	sb.write_string('[\n')
	for i, it in items {
		if i > 0 {
			sb.write_string(',\n')
		}
		stream_indent(depth + 1, mut sb)
		stream_node_value(it, depth + 1, mut sb)
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`]`)
}

fn stream_map_node(m MapNode, depth int, mut sb strings.Builder) {
	entries := m.entries()
	if entries.len == 0 {
		sb.write_string('{}')
		return
	}
	mut keys := []string{cap: entries.len}
	for entry in entries {
		keys << scalar_value_str(entry.key_value)
	}
	order, last := key_dup_plan(keys)
	sb.write_string('{\n')
	if order.len == 0 {
		for i, k in keys {
			if i > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(k, mut sb)
			sb.write_string(': ')
			stream_node_value(entries[i].value, depth + 1, mut sb)
		}
	} else {
		for j in 0 .. order.len {
			if j > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(keys[order[j]], mut sb)
			sb.write_string(': ')
			stream_node_value(entries[last[j]].value, depth + 1, mut sb)
		}
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`}`)
}

fn stream_node_value(n Node, depth int, mut sb strings.Builder) {
	match n.kind() {
		.scalar_node { stream_scalar_native(n.scalar_node(), mut sb) }
		.sequence_node, .array_node, .map_node, .iterator_node {
			stream_collection(n, depth, mut sb)
		}
		.element         { stream_element(n.element(), depth, mut sb) }
		.text_node       { stream_json_str(n.text_node().value, mut sb) }
		.raw_text_node   { stream_json_str(n.raw_text_node().value, mut sb) }
		.entity_ref_node { stream_json_str(entity_ref_str(n.entity_ref_node().name), mut sb) }
		else             { sb.write_string('null') }
	}
}

// ── tables ────────────────────────────────────────────────────────────────────

fn stream_table(td &TableData, depth int, mut sb strings.Builder) {
	if td.rows.len == 0 {
		sb.write_string('[]')
		return
	}
	sb.write_string('[\n')
	stream_table_rows(td, depth, false, mut sb)
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`]`)
}

fn stream_table_rows(td &TableData, depth int, wrote_any_in bool, mut sb strings.Builder) bool {
	mut wrote_any := wrote_any_in
	// Column names are a pure function of the cell index, so the name list and
	// its duplicate plan are computed once and reused for every row of the same
	// arity (ragged rows recompute only on a change).
	mut keys := []string{cap: td.cols.len}
	mut planned_len := -1
	mut order := []int{}
	mut last := []int{}
	for row in td.rows {
		wrote_any = stream_array_sep(depth, wrote_any, mut sb)
		for keys.len < row.len {
			i := keys.len
			keys << if i < td.cols.len { td.cols[i].name } else { '_${i}' }
		}
		if planned_len != row.len {
			o, l := key_dup_plan(keys[..row.len])
			// clone: V forbids the bare array-to-array assignment (aliasing).
			// Paid once per distinct row arity, not once per row.
			order = o.clone()
			last = l.clone()
			planned_len = row.len
		}
		stream_table_row(row, keys, order, last, depth + 1, mut sb)
	}
	return wrote_any
}

fn stream_table_row(row []TableCellValue, keys []string, order []int, last []int, depth int, mut sb strings.Builder) {
	if row.len == 0 {
		sb.write_string('{}')
		return
	}
	sb.write_string('{\n')
	if order.len == 0 {
		for i, cell in row {
			if i > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(keys[i], mut sb)
			sb.write_string(': ')
			stream_table_cell(cell, depth + 1, mut sb)
		}
	} else {
		for j in 0 .. order.len {
			if j > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(keys[order[j]], mut sb)
			sb.write_string(': ')
			stream_table_cell(row[last[j]], depth + 1, mut sb)
		}
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`}`)
}

fn stream_table_cell(c TableCellValue, depth int, mut sb strings.Builder) {
	match c {
		bool         { sb.write_string(if c { 'true' } else { 'false' }) }
		i64          { sb.write_decimal(c) }
		f64          { sb.write_string(format_float(c)) }
		string       { stream_json_str(c, mut sb) }
		NullValue    { sb.write_string('null') }
		ArrayNode    { stream_node_array(c.items, depth, mut sb) }
		MapNode      { stream_map_node(c, depth, mut sb) }
		SequenceNode { stream_node_array(c.items, depth, mut sb) }
	}
}

// ── elements ──────────────────────────────────────────────────────────────────

fn stream_element(e &Element, depth int, mut sb strings.Builder) {
	c := sem_classify(e)
	stream_element_class(e, c, depth, mut sb)
}

fn stream_element_class(e &Element, c SemClass, depth int, mut sb strings.Builder) {
	match c.shape {
		.ref_obj {
			sb.write_string('{\n')
			stream_indent(depth + 1, mut sb)
			sb.write_string('"\$ref": ')
			stream_json_str(c.body_ref, mut sb)
			sb.write_u8(`\n`)
			stream_indent(depth, mut sb)
			sb.write_u8(`}`)
		}
		.table_rows {
			stream_table(c.td, depth, mut sb)
		}
		.table_obj {
			stream_table_object(e, c.td, depth, mut sb)
		}
		.scalar_one {
			s := c.content[0].scalar_node()
			// Sized-numeric element annotation ([port::u16 8080]): the runtime
			// scalar collapsed to int/float, so the name survives only here.
			if dt := e.data_type() {
				if type_name_is_sized_numeric(dt) {
					stream_typed(dt, scalar_value_str(s.value), mut sb)
					return
				}
			}
			stream_scalar_native(s, mut sb)
		}
		.scalar_arr {
			sb.write_string('[\n')
			for i, n in c.content {
				if i > 0 {
					sb.write_string(',\n')
				}
				stream_indent(depth + 1, mut sb)
				stream_scalar_native(n.scalar_node(), mut sb)
			}
			sb.write_u8(`\n`)
			stream_indent(depth, mut sb)
			sb.write_u8(`]`)
		}
		.coll_one {
			stream_collection(c.content[0], depth, mut sb)
		}
		.coll_arr {
			sb.write_string('[\n')
			for i, n in c.content {
				if i > 0 {
					sb.write_string(',\n')
				}
				stream_indent(depth + 1, mut sb)
				stream_collection(n, depth + 1, mut sb)
			}
			sb.write_u8(`\n`)
			stream_indent(depth, mut sb)
			sb.write_u8(`]`)
		}
		.text_str {
			stream_json_str(sem_collect_text(c.content), mut sb)
		}
		.null_val {
			sb.write_string('null')
		}
		.object {
			stream_element_object(e, c, depth, mut sb)
		}
	}
}

// stream_table_object is the attributed-table shape ({attr keys…, "_": rows}).
// The `_` body key is ASSIGNED after the attributes, so an attribute literally
// named `_` keeps its position and loses its value to the table.
fn stream_table_object(e &Element, td &TableData, depth int, mut sb strings.Builder) {
	mut keys := []string{cap: e.attrs.len + 1}
	for a in e.attrs {
		keys << a.name
	}
	keys << '_'
	order, last := key_dup_plan(keys)
	sb.write_string('{\n')
	if order.len == 0 {
		for i, k in keys {
			if i > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(k, mut sb)
			sb.write_string(': ')
			stream_table_object_value(e, td, i, depth + 1, mut sb)
		}
	} else {
		for j in 0 .. order.len {
			if j > 0 {
				sb.write_string(',\n')
			}
			stream_indent(depth + 1, mut sb)
			stream_json_str(keys[order[j]], mut sb)
			sb.write_string(': ')
			stream_table_object_value(e, td, last[j], depth + 1, mut sb)
		}
	}
	sb.write_u8(`\n`)
	stream_indent(depth, mut sb)
	sb.write_u8(`}`)
}

fn stream_table_object_value(e &Element, td &TableData, i int, depth int, mut sb strings.Builder) {
	if i < e.attrs.len {
		stream_attr_value(e.attrs[i], mut sb)
	} else {
		stream_table(td, depth, mut sb)
	}
}

fn stream_element_object(e &Element, c SemClass, depth int, mut sb strings.Builder) {
	mut slots := []SemSlot{}
	mut idx := map[string]int{}

	for ai, a in e.attrs {
		sem_slot_assign(mut slots, mut idx, a.name, SemItem{ src: .attr, aidx: ai })
	}

	if c.has_elements || c.has_collections {
		for n in c.content {
			match n.kind() {
				.element {
					sem_slot_push_keyed(mut slots, mut idx, n.element_head().name,
						SemItem{ src: .element, node: n })
				}
				.text_node {
					tv := n.text_node().value
					if tv.trim_space().len > 0 {
						sem_slot_push_text(mut slots, mut idx, e.attrs, tv)
					}
				}
				.raw_text_node {
					sem_slot_push_text(mut slots, mut idx, e.attrs, n.raw_text_node().value)
				}
				.entity_ref_node {
					sem_slot_push_text(mut slots, mut idx, e.attrs,
						entity_ref_str(n.entity_ref_node().name))
				}
				.scalar_node {
					sem_slot_push_keyed(mut slots, mut idx, '_', SemItem{ src: .scalar, node: n })
				}
				// mixed-content fallback: collection literals alongside
				// elements / attrs route through synthetic keys.
				.sequence_node {
					sem_slot_push_keyed(mut slots, mut idx, '_seq', SemItem{ src: .coll, node: n })
				}
				.array_node {
					sem_slot_push_keyed(mut slots, mut idx, '_arr', SemItem{ src: .coll, node: n })
				}
				.map_node {
					sem_slot_push_keyed(mut slots, mut idx, '_map', SemItem{ src: .coll, node: n })
				}
				.iterator_node {
					// materialized to Sequence form on the way out (the `coll`
					// writer reads an iterator exactly as collection_to_json did).
					sem_slot_push_keyed(mut slots, mut idx, '_seq', SemItem{ src: .coll, node: n })
				}
				.block_content_node {
					for item in n.block_content_node().items {
						if item.is_text_node() {
							iv := item.text_node().value
							if iv.trim_space().len > 0 {
								sem_slot_push_text(mut slots, mut idx, e.attrs, iv)
							}
						}
					}
				}
				else {}
			}
		}
	} else if c.has_attrs {
		if c.all_scalars && c.content.len == 1 {
			sem_slot_assign(mut slots, mut idx, '_', SemItem{ src: .scalar, node: c.content[0] })
		} else if c.all_collections && c.content.len == 1 {
			sem_slot_assign(mut slots, mut idx, '_', SemItem{ src: .coll, node: c.content[0] })
		} else if c.has_text {
			sem_slot_assign(mut slots, mut idx, '_',
				SemItem{ src: .text, text: sem_collect_text(c.content) })
		}
	}

	stream_slots_object(slots, e.attrs, depth, mut sb)
}
