module cx

import strings

// map_carrier.v — the ONE map representation, Ring-0.
//
// RULED: RP-3 (ledger/rulings_2026_09_02_cxdm_representation_1119.md): maps
// have a single runtime carrier, `MapNode`, whose entries are inline
// `MapEntry` values in one array. The program-layer `__cx_map__` envelope —
// an `Element` per map PLUS an `Element` per field — retires; it cost 96 B of
// pure carrier per 15-byte field and 15 MB of the JSON lane's 35 MB.
//
// This file is the surface every layer builds and reads maps through, so the
// carrier is named in ONE place. `code` and `platform` reach it as `cx.mk_map`
// / `n.is_map_node()` / `n.map_entries()`; nothing outside `vcx/cx` needs to
// know a MapEntry's field names to build an ordinary string-keyed map.

// ── construction ─────────────────────────────────────────────────────

// mk_entry builds a STRING-keyed entry — the overwhelmingly common shape
// (every JSON/YAML/TOML object key, every stdlib-built option or result map).
pub fn mk_entry(key string, value Node) MapEntry {
	return MapEntry{
		key_type:  .string_type
		key_value: sv_string(key)
		value:     value
	}
}

// mk_entry_kind builds an entry whose key carries a NON-string kind — the
// `{1: v}` / `{1.10::decimal: v}` shapes (#777/#918). `kind` is a KindName;
// an unknown or `string` kind falls back to the string-keyed entry, which is
// what the historical image heuristic produced.
pub fn mk_entry_kind(kind string, key string, value Node) MapEntry {
	if kind == '' || kind == 'string' {
		return mk_entry(key, value)
	}
	// CKEY-1: a compound kind carries its canonical image as given.
	if is_compound_key_kind(kind) {
		return mk_entry_compound(key, value)
	}
	sn := coerce_scalar_public(kind, key)
	return MapEntry{
		key_type:  sn.data_type
		key_value: sn.value
		value:     value
	}
}

// mk_entry_decl builds a DECLARATION-ONLY entry `{k: ::T}` (RULED: MSS-4,
// #917): the field is declared with kind T and its value is ABSENT. The
// placeholder null MUST NOT be read while decl_kind is set.
pub fn mk_entry_decl(key string, decl_kind string) MapEntry {
	return MapEntry{
		key_type:  .string_type
		key_value: sv_string(key)
		value:     mk_decl_value(decl_kind)
	}
}

// mk_map wraps an entry list as a map value.
pub fn mk_map(entries []MapEntry) Node {
	return mk_map_node(MapNode{ es: entries })
}

// mk_empty_map is the `{}` value.
pub fn mk_empty_map() Node {
	return mk_map_node(MapNode{})
}

// ── reads ────────────────────────────────────────────────────────────

// ── compound keys (RULED: CKEY-1) ───────────────────────────────────
//
// cxdm §2.6 (CKEY-1): a map key — and so a set member — is a key scalar OR a
// COMPOUND key: a sequence or an array whose members are key scalars or
// compound keys themselves. A compound key's identity is its CANONICAL BYTES
// (the cx canonical form of the normalized key), so equality, the duplicate
// rule, the lookup and the canonical key order all read one string.
//
// Carrier: a compound entry holds `key_type = .invalid_type` (the ScalarType
// zero, which no scalar key ever carries — #1211) and its canonical image as
// a string `key_value`. Nothing grows on MapEntry (the bench/repr budget);
// the key's value is re-read from its image where a caller needs the node
// (`key_node`). Every reader of a key's (kind, image) pair — the binary
// codecs, the AST JSON, the map/set natives — carries a compound key as the
// kind `array` / `sequence` with that image, so no codec needs a new tag.

// compound_key_max_depth bounds a compound key's nesting (a key is data a
// reader reads; a hostile depth must refuse, not recurse unbounded).
pub const compound_key_max_depth = 64

// is_compound_key_kind reports whether a key kind name names a compound key.
pub fn is_compound_key_kind(kind string) bool {
	return kind == 'array' || kind == 'sequence'
}

// is_compound reports whether the entry's key is a compound key (CKEY-1).
pub fn (e MapEntry) is_compound() bool {
	return e.key_type == .invalid_type && e.key_value.is_string()
}

// mk_entry_compound builds an entry keyed by a compound key whose CANONICAL
// image is `image` (as map_key_id_of answers it).
pub fn mk_entry_compound(image string, value Node) MapEntry {
	return MapEntry{
		key_type:  .invalid_type
		key_value: sv_string(image)
		value:     value
	}
}

// mk_entry_compound_checked builds a compound entry from a DECODED (kind,
// image) — AST JSON, ast_bin, data-bin — re-reading the image through the
// compound-key read: a wire that names `array` with an image that is not a
// canonical array key (or names the wrong kind) is refused, never taken as
// the string it spells.
pub fn mk_entry_compound_checked(kind string, image string, value Node) !MapEntry {
	rk, ri := read_compound_key_src(image) or {
		return error('a decoded compound map key `${image}` is not a key: ${err.msg()}')
	}
	if rk != kind || ri != image {
		return error('a decoded compound map key `${image}` (kind ${kind}) is not canonical — its canonical key is ${rk} ${ri} (cxdm §2.6.1, cx-err:CXERMAP-BADKEY)')
	}
	return mk_entry_compound(image, value)
}

// key_matches reports whether the entry's key IS the (kind, normalized
// image) identity a lookup computed with map_key_id_of. Kind-strict.
pub fn (e MapEntry) key_matches(kind string, image string) bool {
	if e.is_compound() {
		return is_compound_key_kind(kind) && e.key_value.string_value() == image
	}
	if is_compound_key_kind(kind) {
		return false
	}
	if scalar_type_name(e.key_type) != kind {
		return false
	}
	return map_normalized_key_image(kind, scalar_value_str(e.key_value)) == image
}

// key_node materializes the entry's key as a value: the typed scalar, or
// (CKEY-1) the compound key re-read from its canonical image — a native
// SequenceNode / ArrayNode.
pub fn (e MapEntry) key_node() Node {
	if e.is_compound() {
		return compound_key_node(e.key_value.string_value())
	}
	if e.key_type == .string_type {
		return mk_string(scalar_value_str(e.key_value))
	}
	return mk_scalar_node(ScalarNode{ data_type: e.key_type, value: e.key_value })
}

// compound_key_node re-reads a compound key from its canonical image. The
// image is the canonical emitter's own output, so the read is its inverse; a
// failed read (never expected) answers the image as a string rather than
// panicking.
pub fn compound_key_node(image string) Node {
	mut p := new_parser(image)
	p.skip_ws()
	if p.at_end() {
		return mk_string(image)
	}
	if p.peek() == `(` {
		n := p.parse_sequence_literal() or { return mk_string(image) }
		return n
	}
	if p.peek() == `[` {
		p.advance()
		n := p.parse_array_literal() or { return mk_string(image) }
		return n
	}
	return mk_string(image)
}

// ckey_scalar_type_ok — the admissible key scalars (cxdm §2.6): every scalar
// kind but atom, null and the two temporal spans.
fn ckey_scalar_type_ok(t ScalarType) bool {
	return t in [.int_type, .float_type, .string_type, .bool_type, .date_type, .datetime_type,
		.time_type, .bytes_type, .decimal_type, .bigint_type]
}

// map_key_id_of reads ANY key value as its (kind, normalized image) identity:
// a key scalar answers its kind and normalized image (NFC strings, canonical
// numerics — map_normalized_key_image); a sequence or array (CKEY-1) answers
// `sequence` / `array` and its CANONICAL BYTES after normalization:
//
//   • a sequence inside a sequence flattens (cxdm §1, the data reading);
//   • a sequence of ONE member is that member (a single value is a sequence
//     of one) — `(3)` keys as the int 3, `([1, 2])` as the array;
//   • an EMPTY sequence is absence and refuses, at any depth: a key is a
//     present value (an empty ARRAY `[]` is a present value and is admitted);
//   • every scalar member normalizes as a scalar key does.
//
// A member that is not a key scalar or a compound key — an err, an element,
// a map, a function, an atom, null, a duration or a period — refuses, the
// error naming what was found and where.
pub fn map_key_id_of(n_in Node) !(string, string) {
	n := flatten_node(n_in)
	if n.nkind == .scalar_node || n.nkind == .text_node {
		sn := ckey_norm_scalar(n, '')!
		kind := scalar_type_name(sn.scalar_kind())
		return kind, scalar_value_str(sn.scalar_value())
	}
	norm := ckey_norm(n, '', 0)!
	if norm.nkind == .scalar_node {
		return scalar_type_name(norm.scalar_kind()), scalar_value_str(norm.scalar_value())
	}
	mut b := strings.new_builder(32)
	cx_write_collection_item(norm, false, mut b)
	image := b.str()
	ckind := if norm.nkind == .array_node { 'array' } else { 'sequence' }
	return ckind, image
}

fn ckey_where(path string) string {
	return if path == '' { 'the key' } else { 'member ${path} of the key' }
}

fn ckey_norm_scalar(n Node, path string) !Node {
	if n.nkind == .text_node {
		return mk_string(cx_nfc_name(n.text_node().value))
	}
	t := n.scalar_kind()
	if !ckey_scalar_type_ok(t) {
		return error('${ckey_where(path)} is ${scalar_type_name(t)}, not an admissible key scalar (cxdm §2.6: never atom, null, duration or period)')
	}
	if t == .string_type {
		v := n.scalar_value()
		s := if v.is_string() { v.string_value() } else { scalar_value_str(v) }
		return mk_string(cx_nfc_name(s))
	}
	if t == .float_type && n.scalar_value().is_float() && !cx_f64_is_finite(n.scalar_value().float_value()) {
		return error('${ckey_where(path)} is a non-finite float — NaN and infinity have no canonical form (canonical.md §2.5)')
	}
	kind := scalar_type_name(t)
	mut img := map_normalized_key_image(kind, scalar_value_str(n.scalar_value()))
	if t == .datetime_type && is_datetime(img) {
		img = canonical_dt_text(img)
	}
	if t == .time_type && is_time(img) {
		img = canonical_time_text(img)
	}
	sn := coerce_scalar_strict(kind, img) or { return n }
	return mk_scalar_node(sn)
}

fn ckey_norm(n Node, path string, depth int) !Node {
	if depth > compound_key_max_depth {
		return error('a compound key nests deeper than ${compound_key_max_depth} levels')
	}
	match n.nkind {
		.scalar_node, .text_node {
			return ckey_norm_scalar(n, path)
		}
		.sequence_node {
			mut flat := []Node{}
			ckey_flatten_seq(n.sequence_node().items, mut flat)
			if flat.len == 0 {
				return error('${ckey_where(path)} is the empty sequence — absence is not a key (a key is a present value)')
			}
			if flat.len == 1 {
				return ckey_norm(flat[0], path, depth + 1)
			}
			mut items := []Node{cap: flat.len}
			for i, it in flat {
				items << ckey_norm(it, '${path}[${i + 1}]', depth + 1)!
			}
			return mk_sequence_node(SequenceNode{ items: items })
		}
		.array_node {
			src := n.array_node().items
			mut items := []Node{cap: src.len}
			for i, it in src {
				items << ckey_norm(it, '${path}[${i + 1}]', depth + 1)!
			}
			return mk_array_node(ArrayNode{ items: items })
		}
		.element {
			e := n.element()
			if e.name == 'err' {
				return error('${ckey_where(path)} is an err — an error is not a key')
			}
			return error('${ckey_where(path)} is the element [${e.name}] — project a key from it')
		}
		.map_node {
			return error('${ckey_where(path)} is a map — a map is not a key')
		}
		else {
			return error('${ckey_where(path)} is a ${n.nkind}, not a key scalar, sequence or array')
		}
	}
}

fn ckey_flatten_seq(items []Node, mut out []Node) {
	for it in items {
		if it.nkind == .sequence_node {
			ckey_flatten_seq(it.sequence_node().items, mut out)
		} else {
			out << it
		}
	}
}

// ── the text boundary (RULED: CKEY-1) ───────────────────────────────
//
// JSON object keys are text, and so are the keys of the YAML, TOML and XML
// projections this build writes. A compound key has no text spelling a
// reader would give back as the same key, so a projection whose keys must
// be text REFUSES a map holding one, by name — never coerces it to its image
// (cxdm §2.6; conversions.md, non-string map keys).

// compound_key_at answers the path and image of the first compound map key
// inside `n` (depth-first), or none.
pub fn compound_key_at(n Node) ?(string, string) {
	// The walk that names the path builds one path string per node; every
	// emit runs this check, and almost every value has no compound key, so a
	// walk that only answers whether there is one goes first (cx-private#1869:
	// it was a tenth of a 1 MB [$json:emit]).
	if !has_compound_key(n) {
		return none
	}
	return compound_key_walk(n, '')
}

// has_compound_key reports whether any map inside `n` holds a compound key —
// the allocation-free half of compound_key_at.
pub fn has_compound_key(n Node) bool {
	match n.nkind {
		.map_node, .element, .sequence_node, .array_node {
			// node_flag_compound is set at construction (cx-private#1926 slice
			// 1); the walk runs only on a hit, to confirm it.
			if n.flags & node_flag_compound == 0 {
				$if cx_flagcheck ? {
					if has_compound_key_walk(n) {
						panic('cx_flagcheck: node_flag_compound clear on a node the walk finds a compound key under')
					}
				}
				return false
			}
			return has_compound_key_walk(n)
		}
		.document_node {
			for it in n.document_node().elements {
				if has_compound_key(it) {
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

// has_compound_key_walk is the walk itself (the reference the bit stands for).
fn has_compound_key_walk(n Node) bool {
	match n.nkind {
		.map_node {
			// a shaped map's keys are plain (MapShape): only its values can hold one
			if n.map_is_shaped() {
				for v in n.map_shaped_vals() {
					if has_compound_key(v) {
						return true
					}
				}
				return false
			}
			for e in n.map_node().entries() {
				if e.is_compound() {
					return true
				}
				if e.decl_kind() == '' && has_compound_key(e.value) {
					return true
				}
			}
		}
		.element {
			for it in n.element().items {
				if has_compound_key(it) {
					return true
				}
			}
		}
		.sequence_node {
			for it in n.sequence_node().items {
				if has_compound_key(it) {
					return true
				}
			}
		}
		.array_node {
			for it in n.array_node().items {
				if has_compound_key(it) {
					return true
				}
			}
		}
		.document_node {
			for it in n.document_node().elements {
				if has_compound_key(it) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

fn compound_key_walk(n Node, path string) ?(string, string) {
	match n.nkind {
		.map_node {
			for e in n.map_node().entries() {
				if e.is_compound() {
					at := if path == '' { '/' } else { path }
					return at, e.key_value.string_value()
				}
			}
			for e in n.map_node().entries() {
				if e.decl_kind() != '' {
					continue
				}
				if hp, hi := compound_key_walk(e.value, '${path}/${e.key_str()}') {
					return hp, hi
				}
			}
		}
		.element {
			el := n.element()
			for i, it in el.items {
				if hp, hi := compound_key_walk(it, '${path}/${el.name}[${i + 1}]') {
					return hp, hi
				}
			}
		}
		.sequence_node {
			for i, it in n.sequence_node().items {
				if hp, hi := compound_key_walk(it, '${path}[${i + 1}]') {
					return hp, hi
				}
			}
		}
		.array_node {
			for i, it in n.array_node().items {
				if hp, hi := compound_key_walk(it, '${path}[${i + 1}]') {
					return hp, hi
				}
			}
		}
		.document_node {
			for i, it in n.document_node().elements {
				if hp, hi := compound_key_walk(it, '${path}[${i + 1}]') {
					return hp, hi
				}
			}
		}
		else {}
	}
	return none
}

// compound_key_boundary_error is the refusal a text projection answers.
pub fn compound_key_boundary_error(fmt string, path string, image string) IError {
	return error('cx-err:CXER0100 E_COMPOUND_KEY_AT_BOUNDARY: ${fmt} keys are text — the map at ${path} carries the compound key ${image} (cxdm §2.6); project the key to a string first (cx-err:CXERMAP-KEYTEXT)')
}

// refuse_compound_keys checks a node bound for a text projection.
pub fn refuse_compound_keys(fmt string, n Node) ! {
	if path, image := compound_key_at(n) {
		return compound_key_boundary_error(fmt, path, image)
	}
}

// refuse_compound_keys_doc checks every top-level node of a document.
pub fn refuse_compound_keys_doc(fmt string, doc Document) ! {
	for i, it in doc.elements {
		// the allocation-free check first, as compound_key_at does: the
		// path-naming walk builds a path string per node and reads every map
		// through its entry view (cx-private#1925: a 300k-record
		// --from=json --to=json spent most of its emit here)
		if !has_compound_key(it) {
			continue
		}
		if path, image := compound_key_walk(it, '[${i + 1}]') {
			return compound_key_boundary_error(fmt, path, image)
		}
	}
}

// key_str is an entry key's canonical string image — the spelling the
// envelope carried in an entry Element's `name`, so every site that read
// `entry_element.name` reads this instead.
pub fn (e MapEntry) key_str() string {
	return scalar_value_str(e.key_value)
}



// key_image_is reports whether the entry's key IMAGE is `k` — what every
// lookup site used to spell `e.key_str() == k`. #1240: `key_str()` FORMATS
// the key (`int.str()`, the Ryū float renderer) on every probe of every
// entry, so a probe into a 10k int-keyed map allocated 10k strings. Here a
// string key compares its payload directly; an int key compares numerically
// after a canonical-image check on `k` (the image of an int is unique —
// optional `-`, no leading zero unless the whole image is `0` — so the
// numeric compare is exactly the textual one, without the allocation); the
// remaining kinds (float, bool, null) fall back to the formatted image.
pub fn (e MapEntry) key_image_is(k string) bool {
	// CKEY-1: a compound key is never the IMAGE of a name-keyed probe — the
	// kind-agnostic `.name` surface reads string-shaped keys only.
	if e.is_compound() {
		return false
	}
	match e.key_value.kind() {
		.string_kind { return e.key_value.string_value() == k }
		.int_kind {
			if !is_canonical_int_image(k) {
				return false
			}
			return e.key_value.int_value() == k.i64()
		}
		else { return scalar_value_str(e.key_value) == k }
	}
}

// is_canonical_int_image: `0`, or an optional `-` followed by a non-zero
// digit and digits, at most 19 digits (i64 range is checked by the compare).
fn is_canonical_int_image(k string) bool {
	mut i := 0
	if k.len > 0 && k[0] == `-` {
		i = 1
	}
	if i >= k.len || k.len - i > 19 {
		return false
	}
	if k[i] == `0` {
		return k.len == 1
	}
	for j := i; j < k.len; j++ {
		if k[j] < `0` || k[j] > `9` {
			return false
		}
	}
	return true
}

// key_kind is an entry key's KindName (`string`, `int`, `decimal`, …).
pub fn (e MapEntry) key_kind() string {
	if e.is_compound() {
		img := e.key_value.string_value()
		return if img.len > 0 && img[0] == `[` { 'array' } else { 'sequence' }
	}
	return scalar_type_name(e.key_type)
}

// is_decl reports a declaration-only entry (MSS-4): the value is ABSENT.
pub fn (e MapEntry) is_decl() bool {
	return e.value.flags & node_flag_decl != 0
}

// decl_kind is a declaration-only entry's declared kind, or '' for a valued
// entry (the kind rides the value placeholder, mk_decl_value).
pub fn (e MapEntry) decl_kind() string {
	if e.value.flags & node_flag_decl != 0 {
		return unsafe { e.value.u.s }
	}
	return ''
}

// with_decl is `e` declared with `kind` (its value the placeholder), or `e`
// unchanged when `kind` is empty.
pub fn (e MapEntry) with_decl(kind string) MapEntry {
	if kind == '' {
		return e
	}
	return MapEntry{
		key_type:  e.key_type
		key_value: e.key_value
		value:     mk_decl_value(kind)
	}
}

// map_entries reads a map value's entries. A NON-map node reads as the empty
// entry list rather than panicking, so a shape test and a read can be one
// expression at call sites that already established the shape by other means.
pub fn (n Node) map_entries() []MapEntry {
	if n.nkind != .map_node {
		return []MapEntry{}
	}
	return n.map_node().entries()
}

// map_shape_or_nil — the shape of a shape-shared map, nil for a plain one
// (cx-private#1925): readers that make records reuse it.
pub fn (n Node) map_shape_or_nil() &MapShape {
	if !n.map_is_shaped() {
		return unsafe { nil }
	}
	return n.shaped_map().shape
}

// map_get returns the value of the FIRST entry whose key image is `key`, or
// `none`. Declaration-only entries (MSS-4) are ABSENT and never match.
pub fn (n Node) map_get(key string) ?Node {
	if n.nkind != .map_node {
		return none
	}
	if n.flags & node_flag_shaped != 0 {
		s := n.shaped_map()
		i := s.shaped_pos(key)?
		return unsafe { s.vals[i] }
	}
	m := n.map_raw()
	// #1240-Q1 — the index answers in one probe for a wide map. A hit whose
	// entry is DECLARATION-ONLY is not an answer (MSS-4: the key is present,
	// the value is absent), and a later entry with the same image may carry a
	// real value — so that one rare case continues as the ordered scan from
	// the next position rather than guessing.
	if m.idx != unsafe { nil } {
		if i := m.idx.image_pos(key, m.len()) {
			// a logged map (cx-core-code#411) answers from its log
			e := map_logged_entry_at(n, i) or { m.entries()[i] }
			if e.decl_kind() == '' {
				return e.value
			}
			for j := i + 1; j < m.len(); j++ {
				ej := m.entries()[j]
				if ej.decl_kind() == '' && ej.key_image_is(key) {
					return ej.value
				}
			}
		}
		return none
	}
	for e in m.entries() {
		if e.decl_kind() == '' && e.key_image_is(key) {
			return e.value
		}
	}
	return none
}

// map_has reports whether the map carries `key` — INCLUDING a
// declaration-only entry, whose key is present even though its value is not.
pub fn (n Node) map_has(key string) bool {
	if n.nkind != .map_node {
		return false
	}
	if n.flags & node_flag_shaped != 0 {
		n.shaped_map().shaped_pos(key) or { return false }
		return true
	}
	m := n.map_raw()
	// #1240-Q1: map_has counts a declaration-only entry, so the index — which
	// keys EVERY entry — answers it outright.
	if m.idx != unsafe { nil } {
		m.idx.image_pos(key, m.len()) or { return false }
		return true
	}
	for e in m.entries() {
		if e.key_image_is(key) {
			return true
		}
	}
	return false
}

// map_get_str reads a string-valued entry, or `none` when absent or
// non-string.
pub fn (n Node) map_get_str(key string) ?string {
	v := n.map_get(key) or { return none }
	if v.is_string() {
		return v.string_value()
	}
	return none
}

// map_set returns a map with `key` bound to `value` — replacing the first
// entry with that key image in place (order preserved), else appending. This
// is last-value-wins over an ordered entry list, the rule every envelope site
// implemented by hand.
pub fn (n Node) map_set(key string, value Node) Node {
	mut entries := n.map_entries().clone()
	for i, e in entries {
		if e.key_image_is(key) {
			entries[i] = MapEntry{
				key_type:  e.key_type
				key_value: e.key_value
				value:     value
			}
			return mk_map(entries)
		}
	}
	entries << mk_entry(key, value)
	return mk_map(entries)
}

// entries answers the map's entries in insertion order — the one way to read
// them (cx-core-code#133: `es` may be empty for a map whose members live in a
// grown buffer's key store).
@[inline]
pub fn (m &MapNode) entries() []MapEntry {
	if m.es.len == 0 || m.es.data != unsafe { nil } {
		return m.es
	}
	return map_keyed_entries(m)
}

// len answers the map's entry count without materializing anything.
@[inline]
pub fn (m &MapNode) len() int {
	return m.es.len
}
