@[has_globals]
module code

// ── cx-stdlib/map natives (#925, RULED: PYE-1) ────────────────────────────
//
// The `map-` primitives stdlib/map.cx bottoms out in (the strings.cx
// pattern: thin CX wrappers over natives, prefixed so they never clash
// with a language-core builtin). They implement
// spec/03-approved/stdlib/map.md over THE runtime map representation,
// `cx.MapNode` — a map literal, a `cx:parse` / `json:parse` result and a
// `[?to-map]` row are all the same carrier. RULED: RP-3 (#1206): they used
// to be two, the eval lane's `__cx_map__` envelope and the data lane's
// MapNode, and this file's job was reconciling them.
//
// Key identity everywhere is the (kind, image) pair (cxdm §2.6/§5.1,
// RULED: 777-1a; string images NFC), through ONE normalization
// (map_native_key_id) so `get`/`contains`/`remove`/`put` and the literal
// reader can never disagree.

import cx

// map_native_entry is the normalized view of one map entry, whichever
// representation it came from.
struct MapNativeEntry {
	kind  string // CXDM kind name ('int', 'string', …)
	image string // canonical value image (NFC for strings)
	decl  string // MSS-4 declaration kind ('' for a valued entry)
	value cx.Node
}

// map_native_entries normalizes a map argument. none = not a map.
fn map_native_entries(n cx.Node) ?[]MapNativeEntry {
	if n.is_map_node() {
		n_mp := n.map_node()
		mut out := []MapNativeEntry{cap: n_mp.len()}
		for e in n_mp.entries() {
			// CKEY-1: key_kind names a compound key `array` / `sequence`,
			// whose image is already its canonical identity.
			kind := e.key_kind()
			image := map_native_norm_image(kind, cx.scalar_value_str_public(e.key_value))
			out << MapNativeEntry{ kind: kind, image: image, decl: e.decl_kind(), value: e.value }
		}
		return out
	}
	note_operand_fault('map', 'map-', 'map', n)
	return none
}

// map_native_norm_image canonicalizes a key image within its kind so two
// spellings of one value share one identity (hex ints, decimal scale,
// NFC strings) — the same normalization read_map_key applies at parse.
fn map_native_norm_image(kind string, image string) string {
	// #1240-Q1: ONE spelling of the rule, in Ring-0 beside the carrier, so the
	// probe's identity and the kind-qualified index's key are the same code.
	return cx.map_normalized_key_image(kind, image)
}

// map_native_key_of reads the lookup ARGUMENT's (kind, image) pair.
// none = not an admissible key scalar.
fn map_native_key_of(n cx.Node) ?(string, string) {
	k := meta_unwrap(n)
	if k.is_scalar_node() {
		kind := cx.scalar_type_name_public(k.scalar_kind())
		if kind in ['atom', 'null', 'duration', 'period'] {
			return none
		}
		// CKEY-1 (cxdm §2.6.1): a non-finite float has no canonical form, so
		// it is no key — `(inf)` refuses, and so does the bare inf.
		if k.scalar_value().is_float() && !cx.cx_f64_is_finite(k.scalar_value().float_value()) {
			return none
		}
		return kind, map_native_norm_image(kind, cx.scalar_value_str_public(k.scalar_value()))
	}
	if k.is_text_node() {
		k_txt := k.text_node()
		return 'string', cx.cx_nfc_name(k_txt.value)
	}
	// RULED: CKEY-1 — a sequence or an array of key scalars is a COMPOUND
	// key (cxdm §2.6); its identity is its canonical bytes, read by the one
	// Ring-0 normalization the readers and the canonical form share.
	if ckey_is_collection(k) {
		kind, image := cx.map_key_id_of(k) or { return none }
		return kind, image
	}
	return none
}

// ckey_is_collection reports a sequence or array value in either carrier —
// the native SequenceNode / ArrayNode or the program's `__cx_seq__` /
// `__cx_arr__` / anonymous envelope (RULED: CKEY-1).
fn ckey_is_collection(k cx.Node) bool {
	if k.is_sequence_node() || k.is_array_node() {
		return true
	}
	if k.is_element() {
		el := k.element()
		return el.name == '' || el.name == seq_marker_name || el.name == arr_marker_name
	}
	return false
}

// ckey_compound_candidate — where a key position historically read a
// sequence by its string value (a `[yield-map]` / `[?to-map]` / `[?entry]`
// key — a one-node path result is the common case), a COMPOUND key is an
// array of any length or a sequence of two or more members (RULED: CKEY-1);
// an empty or one-member sequence keeps that reading.
fn ckey_compound_candidate(k cx.Node) bool {
	if k.is_array_node() {
		return true
	}
	if k.is_sequence_node() {
		return k.sequence_node().items.len >= 2
	}
	if k.is_element() {
		el := k.element()
		if el.name == arr_marker_name {
			return true
		}
		if el.name == '' || el.name == seq_marker_name {
			return el.items.len >= 2
		}
	}
	return false
}

// map_native_key_refusal is why a lookup argument is not a key: for a
// sequence or array, the Ring-0 normalization's own words (which member,
// what it is); '' otherwise (the verb's fixed message says it).
fn map_native_key_refusal(n cx.Node) string {
	k := meta_unwrap(n)
	if ckey_is_collection(k) {
		cx.map_key_id_of(k) or { return ' — ${err.msg()}' }
	}
	return ''
}

// ckey_lift re-reads a compound key (a native SequenceNode / ArrayNode from
// cx.compound_key_node) in the program's carriers, so a key handed back by
// map:keys, set:members or for-each equals the literal that built it.
fn ckey_lift(n cx.Node) cx.Node {
	if n.is_array_node() {
		mut items := []cx.Node{}
		for it in n.array_items() {
			items << ckey_lift(it)
		}
		return mk_arr_value(items) // cx-examples#249: the program's array carrier
	}
	if n.is_sequence_node() {
		mut items := []cx.Node{}
		for it in n.sequence_node().items {
			items << ckey_lift(it)
		}
		return fp_mk_seq(items)
	}
	if n.is_text_node() {
		return cx.mk_string(n.text_node().value)
	}
	return n
}

// map_native_rebuild builds the map back from normalized entries, each key
// carrying its kind DIRECTLY (RULED: RP-3 — the carrier types its own keys;
// 777-1a / #927).
fn map_native_rebuild(entries []MapNativeEntry) cx.Node {
	mut out := []cx.MapEntry{cap: entries.len}
	for e in entries {
		out << cx.mk_entry_kind(e.kind, e.image, e.value).with_decl(e.decl)
	}
	return cx.mk_map(out)
}

// map_native_key_scalar materializes an entry's key as a typed scalar
// (the map:keys / for-each item shape).
fn map_native_key_scalar(e MapNativeEntry) cx.Node {
	if cx.is_compound_key_kind(e.kind) {
		return ckey_lift(cx.compound_key_node(e.image))
	}
	if e.kind == 'string' {
		return cx.mk_string(e.image)
	}
	sn := cx.coerce_scalar_strict(e.kind, e.image) or {
		return cx.mk_string(e.image)
	}
	return cx.mk_scalar_node(sn)
}

fn map_native_err(msg string) cx.Node {
	return mk_err('cx-err:CXER0100', msg)
}

// eval_map_builtin dispatches the map- native primitives. Reached from the
// higher-order built-in path (mut env for for-each's callable). Returns
// none for a non-map- name.
fn eval_map_builtin(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'map-get' { return map_native_get(args) }
		'map-put' { return map_native_put_fold(args, env) }
		'map-keys' { return map_native_keys(args) }
		'map-values' { return map_native_values(args) }
		'map-entries' { return map_native_entry_pairs(args) }
		'map-size' { return map_native_size(args) }
		'map-contains' { return map_native_contains(args) }
		'map-entry' { return map_native_entry_fn(args) }
		'map-merge' { return map_native_merge(args) }
		'map-remove' { return map_native_remove(args) }
		'map-for-each' { return map_native_for_each(args, mut env) }
		else { return none }
	}
}

// map_native_operand validates arity + the map operand; the error VALUE
// (errors-are-values) rides the V error channel's message as a marker the
// callers convert back via map_native_err.
fn map_native_operand(args []cx.Node, fname string, want_args int) ![]MapNativeEntry {
	if args.len != want_args {
		return error('[\$map:${fname}] wrong arity — expected ${want_args} argument(s), got ${args.len}')
	}
	entries := map_native_entries(args[0]) or {
		return error('[\$map:${fname}] first argument must be a map (cxdm §2.6)')
	}
	return entries
}

// map_native_key_is reports whether a stored entry's key is the (kind, image)
// pair a lookup normalized from its argument — WITHOUT building the
// normalized entry view (#1240). map_native_get / map_native_contains used
// to call map_native_entries per probe, which formatted EVERY key
// (int.str(), the Ryū renderer), NFC-normalized every string key and
// re-coerced every non-string key — three allocations per entry per probe,
// so a probe into a 3,000-entry int-keyed map cost ~9,000 allocations to
// return one value. The identity tested here is exactly
// map_native_entries' (kind, normalized image); only the work moved:
//   string — the stored payload IS the image; compare it, and only when the
//            bytes differ AND the stored key is non-ASCII fall back to the
//            NFC form (a key built by a path that did not normalize)
//   int    — the canonical int image is unique, so MapEntry.key_image_is
//            compares numerically with no formatting
//   other  — the general normalization, per entry (decimal / float / bool
//            keys are rare)
// g_map_nfc_probe (a test's switch; cx-core-code#373): count the stored
// string keys map_native_key_is NFC-normalized to compare (g_map_nfc_keys)
__global (
	g_map_nfc_probe bool
	g_map_nfc_keys  u64
)

fn map_native_key_is(e cx.MapEntry, kind string, image string) bool {
	// CKEY-1: a compound key is its canonical image, kind-strict.
	if e.is_compound() || cx.is_compound_key_kind(kind) {
		return e.key_matches(kind, image)
	}
	if cx.scalar_type_name_public(e.key_type) != kind {
		return false
	}
	if kind == 'string' {
		return map_native_key_is_string(e, image)
	}
	if kind == 'int' {
		return e.key_image_is(image)
	}
	return map_native_norm_image(kind, cx.scalar_value_str_public(e.key_value)) == image
}

// map_native_key_is_string is map_native_key_is's string arm for a stored
// string-kind key: the stored payload IS the image; only when the bytes
// differ AND the stored key is non-ASCII is its NFC form compared (a key built
// by a path that did not normalize). An ASCII key is its own NFC form, so a
// differing one is no match (cx-core-code#373: normalizing every differing
// key cost ~315 instructions an entry of a narrow map's probe).
@[inline]
fn map_native_key_is_string(e cx.MapEntry, image string) bool {
	s := e.key_value.string_value()
	if s == image {
		return true
	}
	if map_native_ascii(s) {
		return false
	}
	if g_map_nfc_probe {
		g_map_nfc_keys++
	}
	return cx.cx_nfc_name(s) == image
}

// map_native_ascii reports whether every byte of s is ASCII
@[inline]
fn map_native_ascii(s string) bool {
	for c in s {
		if c >= 0x80 {
			return false
		}
	}
	return true
}

// map_native_small_find — cx-private#1820 §4 (gap-269): the probe of a NARROW
// map (no index) for the two commonest key arguments, without building the
// argument's normalized image: an int argument is the (int, its canonical
// image) key, so an entry matches when its key is int-kind of the same value
// (map_native_key_is's int arm, without re-parsing the image per entry); an
// ASCII string argument is its own NFC image, so map_native_key_is runs with
// the argument as the image. Answers the first matching position, -1 for
// none, or none when the argument is neither (the caller takes the general
// probe, whose refusals stay its own).
fn map_native_small_find(entries []cx.MapEntry, arg cx.Node) ?int {
	k := meta_unwrap(arg)
	if !k.is_scalar_node() {
		return none
	}
	sk := k.scalar_kind()
	sv := k.scalar_value()
	if sk == cx.ScalarType.int_type && sv.is_int() {
		v := sv.int_value()
		for i, e in entries {
			if e.key_type != cx.ScalarType.int_type {
				continue
			}
			if e.key_value.is_int() {
				if e.key_value.int_value() == v {
					return i
				}
			} else if map_native_key_is(e, 'int', v.str()) {
				return i
			}
		}
		return -1
	}
	if sk == cx.ScalarType.string_type && sv.is_string() {
		str := sv.string_value()
		if !map_native_ascii(str) {
			return none
		}
		// a string-kind entry compared here as map_native_key_is compares it
		// for kind 'string' (the kind by its enum, not its name as a string);
		// any other entry asks map_native_key_is (cx-core-code#373)
		for i, e in entries {
			if e.key_type == cx.ScalarType.string_type {
				if map_native_key_is_string(e, str) {
					return i
				}
			} else if map_native_key_is(e, 'string', str) {
				return i
			}
		}
		return -1
	}
	return none
}

// map_native_map_operand is map_native_operand's arity + shape check that
// yields the carrier's OWN entries (no normalized copy) for the read verbs.
// Same messages, same fault note (a non-map still goes through
// map_native_entries so note_operand_fault fires as before).
fn map_native_map_operand(args []cx.Node, fname string, want_args int) ![]cx.MapEntry {
	if args.len != want_args {
		return error('[\$map:${fname}] wrong arity — expected ${want_args} argument(s), got ${args.len}')
	}
	if args[0].is_map_node() {
		return args[0].map_node().entries()
	}
	map_native_entries(args[0]) or {
		return error('[\$map:${fname}] first argument must be a map (cxdm §2.6)')
	}
	return error('[\$map:${fname}] first argument must be a map (cxdm §2.6)')
}

// map_native_key_operand — map_native_map_operand for the verbs that read a
// map's KEYS (get / contains / size; cx-core-code#373). A shape-shared map
// (cx-core-data#91: the records a decode makes share one key shape) answers its
// shape's keys in place — the same keys at the same positions as its entries,
// plain (no declarations), their values NOT the map's: get reads the value
// with map_value_at — where map_node() builds the map's whole entry list on
// every call (ShapedMap.materialized: 384 bytes a read of a 6-key record).
fn map_native_key_operand(args []cx.Node, fname string, want_args int) !([]cx.MapEntry, bool) {
	if args.len == want_args {
		sh := args[0].map_shape_or_nil()
		if !isnil(sh) {
			return sh.keys, true
		}
	}
	return map_native_map_operand(args, fname, want_args)!, false
}

// map_absent — the answer of a one-key read that finds no value: the empty
// sequence (absence, never an invented null; #584). One node for every miss
// (cx-core-code#373): a value is never written in place, and fp_mk_seq([])
// made a 114-byte element at each absent map-get.
const map_absent = fp_mk_seq([])

// map_native_kind_pos is qx.kind_pos(kind + '\x00' + image, len) without a
// heap block (cx-core-code#373): the kind-qualified key is spelled in a stack
// buffer (the index reads it and never keeps it; the concatenation was 9 B a
// probe), and a plain index (by_kind filled: no growth buffer, no lazy source,
// not int-keyed — each of those leaves by_kind empty) is asked with `in`
// first, as V's `if i := m[k]` makes an error block on every miss (24 B an
// absent key).
fn map_native_kind_pos(qx &cx.MapIndexes, kind string, image string, len int) ?int {
	n := kind.len + 1 + image.len
	if n > 96 {
		return qx.kind_pos(kind + '\x00' + image, len)
	}
	mut buf := [96]u8{}
	unsafe {
		vmemcpy(&buf[0], kind.str, kind.len)
		vmemcpy(&buf[kind.len + 1], image.str, image.len)
	}
	qk := unsafe { tos(&buf[0], n) }
	if qx.by_kind.len > 0 && isnil(qx.grow) && isnil(qx.lazy) {
		if qk !in qx.by_kind {
			return none
		}
		return qx.by_kind[qk]
	}
	return qx.kind_pos(qk, len)
}

// map_native_qindex reads a map's kind-qualified lookup index (#1240-Q1). It
// is present only for a map at or above cx.map_index_threshold; an empty
// result means "probe the ordered entries", never "the key is absent". A
// shape-shared map's is its shape's (the one its entry view carries), read
// without building that view (cx-core-code#373).
@[inline]
fn map_native_qindex(n cx.Node) ?&cx.MapIndexes {
	if !n.is_map_node() {
		return none
	}
	sh := n.map_shape_or_nil()
	ix := if !isnil(sh) { sh.idx } else { n.map_node().idx }
	if ix == unsafe { nil } {
		return none
	}
	return ix
}

fn map_native_get(args []cx.Node) cx.Node {
	// cx-core-code#309: a lazy map the fused passes made with its lookup table answers an int key
	// the table holds from the table — the entry's value, no entry made (fl_pre_get)
	if args.len == 2 {
		if v := fl_pre_get(args[0], args[1]) {
			return v
		}
	}
	// cx-core-code#397: a member of the key-only set store is bound to true
	// (map_chunk_store.v holds no value and no declaration), so a hit on its
	// index answers true without building the set's entry list.
	if args.len == 2 && !args[0].map_is_shaped() && cx.map_set_is_chunked(args[0]) {
		n := args[0].map_len()
		if qx := map_native_qindex(args[0]) {
			kind, image := map_native_key_of(args[1]) or {
				return map_native_err('[$map:get] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
			}
			map_native_kind_pos(qx, kind, image, n) or { return map_absent }
			return cx.mk_bool(true)
		}
	}
	// cx-core-code#411: a map read through its buffer's replace log answers
	// a hit on its index from the log, without building its entry list
	if args.len == 2 && cx.map_is_logged(args[0]) {
		if qx := map_native_qindex(args[0]) {
			kind, image := map_native_key_of(args[1]) or {
				return map_native_err('[$map:get] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
			}
			i := map_native_kind_pos(qx, kind, image, args[0].map_len()) or { return map_absent }
			if e := cx.map_logged_entry_at(args[0], i) {
				if e.decl_kind() != '' {
					return map_absent // declared entry: value reads are ABSENT (MSS-4)
				}
				return e.value
			}
		}
	}
	// cx-core-code#461: a valued chunked store answers a hit on its index
	// from the member's value chunk, without building its entry list (a
	// valued store holds no declaration)
	if args.len == 2 && cx.map_is_valued_chunked(args[0]) {
		if qx := map_native_qindex(args[0]) {
			kind, image := map_native_key_of(args[1]) or {
				return map_native_err('[$map:get] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
			}
			i := map_native_kind_pos(qx, kind, image, args[0].map_len()) or { return map_absent }
			if e := cx.map_valued_entry_at(args[0], i) {
				return e.value
			}
		}
	}
	entries, shaped := map_native_key_operand(args, 'get', 2) or {
		return map_native_err(err.msg())
	}
	if entries.len < cx.map_index_threshold {
		if i := map_native_small_find(entries, args[1]) {
			if i < 0 || entries[i].decl_kind() != '' {
				return map_absent // absence; a declared entry's value reads ABSENT (MSS-4)
			}
			return map_native_value_at(args[0], entries, i, shaped)
		}
	}
	kind, image := map_native_key_of(args[1]) or {
		return map_native_err('[$map:get] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
	}
	// #1240-Q1: one probe for a wide map. The index key is built by the same
	// code as `image` (cx.map_index_key → map_normalized_key_image), so a hit
	// names the entry the scan below would have found.
	if qx := map_native_qindex(args[0]) {
		if i := map_native_kind_pos(qx, kind, image, entries.len) {
			e := entries[i]
			if e.decl_kind() != '' {
				return map_absent // declared entry: value reads are ABSENT (MSS-4)
			}
			return map_native_value_at(args[0], entries, i, shaped)
		}
		return map_absent // absence, never an invented null (#584)
	}
	for i, e in entries {
		if map_native_key_is(e, kind, image) {
			if e.decl_kind() != '' {
				return map_absent // declared entry: value reads are ABSENT (MSS-4)
			}
			return map_native_value_at(args[0], entries, i, shaped)
		}
	}
	return map_absent // absence, never an invented null (#584)
}

// map_native_value_at — the value at position i of the map whose keys are
// `entries` (map_native_key_operand): a shaped map's from its stored values,
// any other's from the entry.
@[inline]
fn map_native_value_at(m cx.Node, entries []cx.MapEntry, i int, shaped bool) cx.Node {
	if shaped {
		return m.map_value_at(i)
	}
	return entries[i].value
}

// map_native_put answers the map with KEY bound to VALUE: the entry that key
// names is replaced in place, or the entry is appended.
//
// #1692: it used to normalize EVERY entry (map_native_entries formats each key
// and NFC-normalizes each string) and rebuild each one, so a fold of N puts
// paid N key renderings per put — 50 000 keys took 542 s. The probe is now
// map_native_get's (the kind-qualified index for a wide map, map_native_key_is
// otherwise, the same key identity), and the other entries are carried over
// as stored: a map's keys are already normalized where it was built.
fn map_native_put(args []cx.Node) cx.Node {
	return map_native_put_x(args, false)
}

// map_native_node_id — a plain map value's MapNode, the identity a fold's
// accumulator is recognised by (nil for any other value, a shaped map too)
fn map_native_node_id(n cx.Node) voidptr {
	if !n.is_map_node() || n.map_is_shaped() {
		return unsafe { nil }
	}
	return voidptr(n.map_raw())
}

// map_native_put_fold is map:put inside a transient fold (cx-core-code#461):
// the step hands its accumulator, once, to this put (reduce_pvec_fold_step's
// test, map-put in pvec_fold_natives). The in-place right follows that
// accumulator, not the last put: a put is the fold's own when its map is the
// node the driver handed this step (f.macc) AND that node is the one the
// fold's own put answered on the step before (f.mnode) — held by nothing
// else — so an absent key appends to it in place
// (cx.map_append_absent_owned) and a present key's replacement through the
// buffer's replace log is recorded on it in place
// (cx.map_replace_present_owned). Only the put on f.macc moves f.mnode and
// spends f.macc; a put on any other map (the init, a map the step or a def it
// calls builds, a map a binding holds) neither reads nor moves the mark and
// answers as outside a fold (keeper core-seat-12131515r,
// issuecomment-7779251608).
fn map_native_put_fold(args []cx.Node, env MatchEnv) cx.Node {
	f := env.pvec_fold
	if isnil(f) || args.len != 3 || isnil(f.macc) {
		return map_native_put(args)
	}
	id := map_native_node_id(args[0])
	if id != f.macc {
		return map_native_put(args)
	}
	own := id == f.mnode
	res := map_native_put_x(args, own)
	rid := map_native_node_id(res)
	mut ff := unsafe { f }
	ff.macc = unsafe { nil }
	// a put that answers its own operand's node without owning it marks
	// nothing: that node is the step's incoming map, which may be held
	ff.mnode = rid
	if !own && rid == id {
		ff.mnode = unsafe { nil }
	}
	return res
}

fn map_native_put_x(args []cx.Node, own bool) cx.Node {
	// cx-core-code#375: a wide map's ABSENT key is probed on its index and
	// appended without reading its entries. A set store (every member bound to
	// true: cx-core-data's keyed / chunked buffers) builds its entry list once
	// per NODE, and every put answers a new node, so reading entries() first
	// materialized the whole set on each put — a fold of 12,000 true puts was
	// quadratic (678 KB a put at 12,000 keys).
	// cx-core-code#411: a PRESENT key is found on the index too and replaced
	// without reading the entries — a wide grown map's replacement is one
	// record in its buffer's replace log (cx map_replace_present), and a
	// logged map builds its entry list only on a generic read.
	if args.len == 3 && args[0].is_map_node() && !args[0].map_is_shaped() {
		if qx := map_native_qindex(args[0]) {
			kind, image := map_native_key_of(args[1]) or {
				return map_native_err('[$map:put] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
			}
			// cx-core-code#461: the kind-qualified key (kind, NUL, image — the
			// new entry's map_index_key, as set:add reads it) is built in this
			// frame, as map:get's probe builds it (map_native_kind_pos), and
			// handed to the append, which neither keeps it nor builds it again:
			// it was two heap strings a put, and map_index_key a third on an
			// ordinary grown buffer
			n := kind.len + 1 + image.len
			if n > 96 {
				qk := kind + '\x00' + image
				if at := qx.kind_pos(qk, args[0].map_len()) {
					return cx.map_replace_present(args[0], at, cx.mk_entry_kind(kind,
						image, args[2]))
				}
				return cx.map_append_absent_q(args[0], cx.mk_entry_kind(kind, image, args[2]), qk)
			}
			mut buf := [96]u8{}
			unsafe {
				vmemcpy(&buf[0], kind.str, kind.len)
				vmemcpy(&buf[kind.len + 1], image.str, image.len)
			}
			qk := unsafe { tos(&buf[0], n) }
			if at := qx.kind_pos(qk, args[0].map_len()) {
				if own {
					return cx.map_replace_present_owned(args[0], at, cx.mk_entry_kind(kind,
						image, args[2]))
				}
				return cx.map_replace_present(args[0], at, cx.mk_entry_kind(kind, image, args[2]))
			}
			if own {
				return cx.map_append_absent_owned(args[0], cx.mk_entry_kind(kind, image, args[2]),
					qk)
			}
			return cx.map_append_absent_q(args[0], cx.mk_entry_kind(kind, image, args[2]), qk)
		}
	}
	entries := map_native_map_operand(args, 'put', 3) or { return map_native_err(err.msg()) }
	kind, image := map_native_key_of(args[1]) or {
		return map_native_err('[$map:put] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
	}
	mut at := -1
	if qx := map_native_qindex(args[0]) {
		if i := qx.kind_pos(kind + '\x00' + image, entries.len) {
			at = i
		}
	} else {
		for i, e in entries {
			if map_native_key_is(e, kind, image) {
				at = i
				break
			}
		}
	}
	new_e := cx.mk_entry_kind(kind, image, args[2])
	if at < 0 {
		// cx-private#1820 §2 (gap-267): an ABSENT key is appended in amortized
		// O(1) — a wide map shares a growth buffer with the map it grew from
		// (cx map_grow.v), so a fold of n puts is linear, not quadratic.
		return cx.map_append_absent(args[0], new_e)
	}
	// cx-core-data#44 (RULED: 1241-a): a PRESENT key keeps every key where it
	// was, so a wide map's answer shares its lookup tables instead of
	// rehashing every key (cx map_replace_present).
	return cx.map_replace_present(args[0], at, new_e)
}

fn map_native_keys(args []cx.Node) cx.Node {
	// cx-core-code#461: a valued chunked store's keys are read member by
	// member, without building the map's entry list (and keeping it on the
	// node) — the same key scalars the general path answers
	if args.len == 1 && cx.map_is_valued_chunked(args[0]) {
		n := args[0].map_len()
		mut vout := []cx.Node{cap: n}
		for i in 0 .. n {
			e := cx.map_valued_entry_at(args[0], i) or { break }
			kind := e.key_kind()
			vout << map_native_key_scalar(MapNativeEntry{
				kind:  kind
				image: map_native_norm_image(kind, cx.scalar_value_str_public(e.key_value))
				value: e.value
			})
		}
		if vout.len == n {
			return fp_mk_seq(vout)
		}
	}
	entries := map_native_operand(args, 'keys', 1) or { return map_native_err(err.msg()) }
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		out << map_native_key_scalar(e)
	}
	return fp_mk_seq(out)
}

// map_native_size counts the carrier's own entries. It used to take
// map_native_operand's normalized copy — every key formatted and re-parsed
// (map_native_norm_image) to answer a count — so `[$map:size $s]` cost one
// key parse per entry per call, and a `set:closure` step reading the size of
// `$seen` each round went quadratic in key parses. The count is the same: the
// normalized view has one entry per stored entry, declarations included.
fn map_native_size(args []cx.Node) cx.Node {
	// cx-core-code#397: a map's count is its length — a set store's node
	// (map_chunk_store.v) would build its whole entry list to answer it.
	if args.len == 1 && args[0].is_map_node() {
		return cx.mk_int(i64(args[0].map_len()))
	}
	entries, _ := map_native_key_operand(args, 'size', 1) or { return map_native_err(err.msg()) }
	return cx.mk_int(i64(entries.len))
}

fn map_native_contains(args []cx.Node) cx.Node {
	// cx-core-code#397: a wide map is probed on its index without reading its
	// entries. A set store (every member bound to true: the key-only and int
	// set stores) builds its entry list once per NODE, and every put answers a
	// new node, so the first contains of each new set materialized the whole
	// set (72 B a member) — mchain-b's fold read 3.5x mchain-f's at 12,000 keys.
	if args.len == 2 && args[0].is_map_node() && !args[0].map_is_shaped() {
		n := args[0].map_len()
		if n >= cx.map_index_threshold {
			if qx := map_native_qindex(args[0]) {
				kind, image := map_native_key_of(args[1]) or {
					return map_native_err('[$map:contains] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
				}
				map_native_kind_pos(qx, kind, image, n) or { return cx.mk_bool(false) }
				return cx.mk_bool(true)
			}
		}
	}
	entries, _ := map_native_key_operand(args, 'contains', 2) or {
		return map_native_err(err.msg())
	}
	if entries.len < cx.map_index_threshold {
		if i := map_native_small_find(entries, args[1]) {
			return cx.mk_bool(i >= 0)
		}
	}
	kind, image := map_native_key_of(args[1]) or {
		return map_native_err('[$map:contains] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
	}
	// #1240-Q1 — same index, and `contains` counts a declaration-only entry
	// (MSS-4: the key is present even though the value is not), so a hit is
	// the answer outright.
	if qx := map_native_qindex(args[0]) {
		map_native_kind_pos(qx, kind, image, entries.len) or { return cx.mk_bool(false) }
		return cx.mk_bool(true)
	}
	for e in entries {
		if map_native_key_is(e, kind, image) {
			return cx.mk_bool(true)
		}
	}
	return cx.mk_bool(false)
}

fn map_native_entry_fn(args []cx.Node) cx.Node {
	if args.len != 2 {
		return map_native_err('[$map:entry] wrong arity — expected KEY and VALUE, got ${args.len}')
	}
	kind, image := map_native_key_of(args[0]) or {
		return map_native_err('[$map:entry] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6, never atom/null)${map_native_key_refusal(args[0])}')
	}
	return map_native_rebuild([
		MapNativeEntry{ kind: kind, image: image, decl: '', value: args[1] },
	])
}

// map_native_merge — cx-private#1820 §2 (gap-267): at the cost of the entries
// merged. The answer is unchanged — the first map's entries, then each later
// map's entries in order, a key already present taking the later value (and
// declaration) in place, every key carried in its normalized (kind, image)
// form — but it no longer scans the whole accumulator for every entry: the
// accumulator is probed through a (kind, image) index, and when the first map
// is a GROWN map (cx map_grow.v — every wide map:put / map:merge answer is
// one) an absent key is appended to it in amortized O(1), so a fold that
// merges one entry per step into a growing map is linear. A present key on
// that path takes ONE copy of the accumulator, after which the call continues
// on its private copy.
fn map_native_merge(args []cx.Node) cx.Node {
	if args.len != 1 {
		return map_native_err('[$map:merge] wrong arity — expected one sequence/array of maps, got ${args.len} argument(s)')
	}
	operand := meta_unwrap(args[0])
	mut maps := []cx.Node{}
	if operand.is_map_node() {
		// a single bare map merges to itself
		maps << operand
	} else {
		note_operand_fault('map', 'map-', 'map', operand)
		maps = iterate(operand)
	}
	for m in maps {
		if !m.is_map_node() {
			_ = map_native_entries(m) or { []MapNativeEntry{} } // notes the operand fault
			return map_native_err('[$map:merge] every item must be a map (cxdm §2.6)')
		}
	}
	if maps.len >= 2 && cx.map_grown_plain(maps[0]) {
		return map_native_merge_grown(maps)
	}
	mut acc := []MapNativeEntry{}
	mut at := map[string]int{}
	for m in maps {
		entries := map_native_entries(m) or {
			return map_native_err('[$map:merge] every item must be a map (cxdm §2.6)')
		}
		for e in entries {
			id := e.kind + '\x00' + e.image
			// read in place: a new key's missed read built an error value (cx-core-code#225)
			i_at := unsafe { &int(at.value_ptr(id)) }
			if !isnil(i_at) {
				i := *i_at
				a := acc[i]
				acc[i] = MapNativeEntry{ kind: a.kind, image: a.image, decl: e.decl, value: e.value }
			} else {
				at[id] = acc.len
				acc << e
			}
		}
	}
	mut out := []cx.MapEntry{cap: acc.len}
	for e in acc {
		out << cx.mk_entry_kind(e.kind, e.image, e.value).with_decl(e.decl)
	}
	return cx.map_growable(out)
}

// map_native_merge_grown is map_native_merge over a first map that is a PLAIN
// grown map (cx.map_grown_plain): its keys are distinct and each is stored in
// its normalized (kind, image) form — the form the general path rebuilds every
// entry into — so it is the general path's accumulator as it stands, and a
// replaced entry is rebuilt exactly as the general path rebuilds it (the later
// value and declaration under the normalized key).
fn map_native_merge_grown(maps []cx.Node) cx.Node {
	mut acc := maps[0]
	mut private := false
	mut priv := []cx.MapEntry{}
	mut at := map[string]int{}
	for mi in 1 .. maps.len {
		for e in maps[mi].map_node().entries() {
			kind := cx.scalar_type_name_public(e.key_type)
			image := map_native_norm_image(kind, cx.scalar_value_str_public(e.key_value))
			id := kind + '\x00' + image
			ent := cx.mk_entry_kind(kind, image, e.value).with_decl(e.decl_kind())
			if private {
				// read in place: a new key's missed read built an error value (cx-core-code#225)
				i_at := unsafe { &int(at.value_ptr(id)) }
				if !isnil(i_at) {
					i := *i_at
					priv[i] = ent
				} else {
					at[id] = priv.len
					priv << ent
				}
				continue
			}
			cur := acc.map_node()
			qx := cur.idx
			mut pos := -1
			if !isnil(qx) {
				if i := qx.kind_pos(id, cur.len()) {
					pos = i
				}
			} else {
				for i, ce in cur.entries() {
					if map_native_key_is(ce, kind, image) {
						pos = i
						break
					}
				}
			}
			if pos < 0 {
				acc = cx.map_append_absent(acc, ent)
				continue
			}
			// A present key: one private copy, indexed, for the rest of the call.
			private = true
			priv = []cx.MapEntry{cap: cur.len() + 8}
			priv << cur.entries()
			for i, ce in priv {
				qk := cx.map_index_key(ce)
				if qk !in at {
					at[qk] = i
				}
			}
			priv[pos] = ent
		}
	}
	if private {
		return cx.map_growable(priv)
	}
	return acc
}

fn map_native_remove(args []cx.Node) cx.Node {
	entries := map_native_operand(args, 'remove', 2) or { return map_native_err(err.msg()) }
	kind, image := map_native_key_of(args[1]) or {
		return map_native_err('[$map:remove] KEY must be an admissible key scalar or a sequence/array of them (cxdm §2.6)${map_native_key_refusal(args[1])}')
	}
	mut out := []MapNativeEntry{cap: entries.len}
	for e in entries {
		if !(e.kind == kind && e.image == image) {
			out << e
		}
	}
	return map_native_rebuild(out)
}

fn map_native_for_each(args []cx.Node, mut env MatchEnv) cx.Node {
	entries := map_native_operand(args, 'for-each', 2) or { return map_native_err(err.msg()) }
	fn_val := args[1]
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		r := apply_fn_value(fn_val, [map_native_key_scalar(e), e.value], mut env) or {
			return err_to_node(err)
		}
		if is_err_node(r) {
			return r
		}
		out << r
	}
	return fp_mk_seq(out)
}

// map_native_values — gap-141 (cx-private#1809, RULED: GAPS-1): the values in
// key (insertion) order, beside map:keys — Python's d.values(). A
// declaration-only entry (MSS-4) binds no value and contributes none.
fn map_native_values(args []cx.Node) cx.Node {
	// cx-core-code#309 piece 134: the values with no key image made (map_values_direct.v)
	if vs := map_values_direct(args) {
		return fp_mk_seq(vs)
	}
	entries := map_native_operand(args, 'values', 1) or { return map_native_err(err.msg()) }
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		if e.decl != '' {
			continue
		}
		out << e.value
	}
	return fp_mk_seq(out)
}

// map_native_entry_pairs answers the (key, value) pairs in key order
// (cx-core-code#197; Python's d.items()): a map walks as a sequence of pairs,
// [?for [in ($k, $v) [$map:entries $m]] …]; a declaration-only entry binds no
// value and contributes none, as values leaves it out.
fn map_native_entry_pairs(args []cx.Node) cx.Node {
	entries := map_native_operand(args, 'entries', 1) or { return map_native_err(err.msg()) }
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		if e.decl != '' {
			continue
		}
		out << fp_mk_seq([map_native_key_scalar(e), e.value])
	}
	return fp_mk_seq(out)
}

// refuse_compound_key_at_emit — RULED: CKEY-1: a projection whose keys are
// text refuses a map holding a compound key, as an err VALUE (the Ring-0
// message carries its own code: cx-err:CXER0100 E_COMPOUND_KEY_AT_BOUNDARY).
fn refuse_compound_key_at_emit(fmt string, v cx.Node) ?cx.Node {
	// The refusal names the key's path over the flattened value, and
	// flattening a parsed document copies every array marker; almost no value
	// holds a compound key, so the allocation-free check runs first — the
	// markers hold the same maps (cx-private#1869: it was a fifth of a 1 MB
	// [$json:emit]).
	if !cx.has_compound_key(v) {
		return none
	}
	cx.refuse_compound_keys(fmt, flatten_node(v)) or {
		msg := err.msg()
		idx := msg.index(' ') or { return mk_err('cx-err:CXER0100', msg) }
		return mk_err(msg[..idx], msg[idx + 1..])
	}
	return none
}
