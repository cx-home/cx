module store
import code {
	mk_err,
}

import cx
import arrow
import os
import sync
import strings
import crypto.sha256
import cxstore

// store_columnar_d_cxstore_columnar.v — #129 PR-D / D5 (#76): the columnar
// (Parquet / Arrow-IPC) document backend, per spec/02-working/
// cxstore_columnar_backend.md (G3 1a/2a/3a/4a/5b).
//
// FRAMING (owner-locked option (a)): columnar is a `document`-model store with a
// columnar AT-REST ENCODING — a PEER to the subtree object model, not built on
// it. It presents the same `[$store]` document API (put-doc / get-doc / list /
// iter / query / delete); columnar is an encoding choice, invisible to the verb
// surface. It is doc-identity only (no Merkle object graph): the store-key is the
// SHA-256 of the doc's strict-canonical bytes, exactly as on every other
// substrate, so `migrate` preserves keys across columnar ↔ any other backend.
//
// FEATURE-GATED: this file (and the `arrow` module / libcx_arrow / libparquet it
// pulls in) compiles ONLY with `-d cxstore_columnar`. The default / core / wasm
// build never links Arrow. stdlib_store.v consults this via a `$if
// cxstore_columnar ?` guard; without the flag, `…?encoding=parquet` errors clearly
// (store_columnar_unbuilt, the gated-substrate posture).
// The Arrow file I/O itself additionally needs `-d cx_arrow_files` on the `arrow`
// module (see vcx/Makefile lib-arrow-files + the test-vcx-columnar gate target).
//
// AT-REST LAYOUT (store.md §8; cx-platform-store#26 slice 3): a document is
// one row of a CXCol (`data-bin`) table. Two reserved columns are ALWAYS
// present:
//   __cx_key :: string   — the doc's store-key (doc-identity), for keyed lookup
//                          (get-doc/exists/delete) and `migrate`.
//   __cx_doc :: string   — the doc's canonical TEXT. This is the reconstruction +
//                          integrity ANCHOR: get-doc returns it verbatim and it
//                          re-hashes to __cx_key (CXER1120 on mismatch). Promoted
//                          scalar field columns are a REDUNDANT projection riding
//                          alongside, used only for query pushdown — never the
//                          source of truth — so reconstruction stays exact and
//                          TOTAL for any document collection (spec §5 totality).
// The table is serialized via the existing vcx/arrow bridge
// (write_parquet_data_bin / write_ipc_data_bin), so every file is a standard
// Parquet / Arrow file (spec §1, §9.6 interop) — no new serializer.
//
// A LOCAL table is a set of PARTS under a MANIFEST (`<path>.manifest`): each
// commit — a put-docs batch, or the delta log's records once they pass
// store_columnar_commit_recs, a flush, a close — writes its documents as a part
// file (`<path>.part-<n>.<ext>`) and a key index LEVEL (`<path>.level-<n>`, a
// CXREFS05 refs image, store_refs_cold.v: its keys → part and row, the aliases
// it set, the keys and aliases it removed, the erasure records), then renames
// the manifest. The levels are the store's cold tier (ms.cold), read in place,
// so neither the documents nor the keys of the committed rows are resident; the
// hot tier (ms.docs, ms.aliases, cold_dead…) holds only what changed since the
// last commit, durable in the delta log. A table written in the single-file
// layout (one file at `<path>` + the `.cxstore-aliases` sidecar) opens and
// reads as before; its first commit converts it. Over s3 a table is the same
// layout, held in a per-open cache and published object for object (see the
// s3 section at the end of this file, cx-platform-store#26).

// store_columnar_reserved_key / _doc are the two reserved column names. The
// double-underscore prefix keeps them out of any plausible user field namespace
// while remaining valid Parquet/Arrow column identifiers.
const store_columnar_reserved_key = '__cx_key'
const store_columnar_reserved_doc = '__cx_doc'

const store_columnar_alias_suffix = '.cxstore-aliases'

// store_columnar_delta_suffix names the local store's durable delta log
// (cx-platform-store#14): the records of every mutation since the last
// snapshot, in the file:// index wire format (store_read_index replays it).
// The Parquet/Arrow file is the snapshot; the log is what rides on it.
const store_columnar_delta_suffix = '.cxstore-delta'

const store_columnar_manifest_suffix = '.manifest'
const store_columnar_manifest_magic = 'CXCOLMAN\tv1'

// store_columnar_commit_recs — the delta log's records a local table holds
// before it commits them as a part (store.md §8): the hot tier stays bounded.
const store_columnar_commit_recs = 8192

// store_columnar_part_rows — the most rows one part file holds (a commit with
// more, such as a single-file table's conversion, writes several; gc writes
// parts of this size).
const store_columnar_part_rows = 65536

// store_columnar_writer/reader dispatch the encoding to the vcx/arrow file
// bridge.
//
// #819: the arrow file bridge is behind its OWN build flag, so this backend's
// flag is not self-sufficient. `-d cxstore_columnar` alone used to fail with
// eight "unknown function: arrow.*" errors pointing at arrow internals, which
// reads as a broken pack rather than a missing flag — and that is exactly how
// #744 was first mis-diagnosed, at the cost of a re-triage.
//
// The requirement is now a STATED contract rather than a build-layer
// coincidence: the arrow-calling arms are `$if cx_arrow_files ?`-guarded and
// the unguarded build refuses at the call with a message naming the flag to
// add. That survives someone invoking `v` directly instead of going through
// `make test-vcx-columnar` (which passes both flags and is green), which
// making one flag imply the other in the Makefile would not.
//
// No shipped-artifact impact: the default `make build` never enables this
// backend, and the whole pack is compile-flag-gated and absent from the
// shipped binary (audit AF-7).
fn store_columnar_missing_arrow_files() IError {
	return error('cxstore columnar file I/O needs the arrow file bridge: rebuild with BOTH ' +
		'`-d cxstore_columnar -d cx_arrow_files` (the supported composition, and what ' +
		'`make test-vcx-columnar` uses) — see #819')
}

fn store_columnar_write_file(framed []u8, path string, encoding string) ! {
	$if cx_arrow_files ? {
		match encoding {
			'arrow-ipc' { arrow.write_ipc_data_bin(framed, path)! }
			else { arrow.write_parquet_data_bin(framed, path)! } // 'parquet' default
		}
		return
	}
	return store_columnar_missing_arrow_files()
}

fn store_columnar_read_file(path string, encoding string) ![]u8 {
	$if cx_arrow_files ? {
		return match encoding {
			'arrow-ipc' { arrow.read_ipc_to_data_bin(path)! }
			else { arrow.read_parquet_to_data_bin(path)! }
		}
	}
	return store_columnar_missing_arrow_files()
}

// store_columnar_open builds a columnar document store over a local table.
// `path` is the resolved .parquet / .arrow table path; `encoding` is 'parquet'
// (default) or 'arrow-ipc'; `codec` is the data-bin compression ('zstd' default
// per G3-Q4, 'none' to disable). On open an existing table is read: its manifest
// and levels (a stated encoding that mismatches the manifest's is a hard
// error), or a single-file table whole, then the delta log over it. The caller
// (stdlib_store.v) has already applied the capability gate.
fn store_columnar_open(url string, path string, encoding string, codec string, read_only bool, schema_text string) cx.Node {
	enc := if encoding == '' { 'parquet' } else { encoding }
	comp := if codec == '' { 'zstd' } else { codec }
	// #891 same-root sharing. Each writable handle commits parts and a manifest
	// from its own state, so two independent writable opens of one path do not
	// merely race — the second commit's manifest drops every part the first
	// committed (and over s3 the whole-object rewrite discards the first's
	// collection outright). That makes a shared live view the only sound multi-handle
	// shape here, exactly as it is for file/cxobj/cxpack (#628), and a loud
	// refusal the only sound answer when the at-rest options disagree.
	if r := store_open_shared_or_conflict('columnar', path, read_only,
		'|document|${enc}|${comp}|${schema_text}')
	{
		return r
	}
	// #1005 cross-process guard. A second WRITING process does not interleave
	// with the first: its next commit's manifest DISCARDS every part the first
	// committed since it opened (and the orphan sweep of either removes the
	// other's parts). The sentinel is a sibling of the columnar file. (The s3 arm —
	// store_columnar_open_s3 — has no local root to lock; its identity is
	// endpoint+bucket+key and its concurrency story is the object store's.)
	clk, clerr, clok := store_root_lock_take('columnar', path, read_only, url)
	if !clok {
		return clerr
	}
	mut ms := &MemStore{
		url:             url
		backend:         'columnar'
		model:           'document'
		encoding:        enc
		compression:     comp
		root:            path
		read_only:       read_only
		is_open:         true
		op_lock:         sync.new_mutex()
		columnar_schema: schema_text
		lock_key:        clk
		col:             &ColState{}
	}
	delta := path + store_columnar_delta_suffix
	if os.exists(path + store_columnar_manifest_suffix) || os.exists(path) || os.exists(delta) {
		store_columnar_load_local(mut ms) or {
			store_columnar_release_cold(mut ms)
			store_root_unlock(clk)
			return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
		}
		if !read_only {
			store_columnar_sweep(ms)
		}
	} else if !read_only {
		// Ensure the parent directory exists so the first commit can persist.
		dir := os.dir(path)
		if dir != '' && dir != '.' {
			os.mkdir_all(dir) or {
				store_root_unlock(clk)
				return mk_err('cx-err:CXER1100',
					'E_STORE_UNRESOLVED_BACKEND: cannot create ${dir}: ${err.msg()}')
			}
		}
	}
	id := store_register(ms)
	// cx-platform-store#14/#26: a writable open that finds a delta log (a run
	// that ended without a close) commits it now — after the registry has
	// loaded the lineage, so the commit's seal follows the lineage it found. A
	// torn tail record (an interrupted append, which the replay stopped
	// before) is never appended past.
	if !read_only && os.exists(delta) {
		store_columnar_commit(mut ms) or {
			{
				mut l := unsafe { g_store_reg_lock }
				l.@lock()
				mut reg := store_reg()
				// cx-platform-store#191: cleared before the delete (see store-close)
				if id in reg.stores {
					reg.stores[id] = unsafe { nil }
					reg.stores.delete(id)
				}
				l.unlock()
			}
			store_columnar_release_cold(mut ms)
			store_root_unlock(clk)
			return store_persist_err(ms, err.msg())
		}
	}
	return store_handle_element(id, ms)
}

// store_columnar_compress_mode maps the codec string to the chunked emitter's
// CompressMode (G3-Q4: zstd default; 'none' disables). Parquet applies its own
// codec inside the shim; the data-bin layer compression is reported as the store's
// codec observable.
fn store_columnar_compress_mode(codec string) cx.CompressMode {
	return if codec == 'none' { cx.CompressMode.never } else { cx.CompressMode.always }
}

// ColumnarFieldSpec is one promoted top-level scalar field → its own typed column.
// `exact` is the Q2 exactness bit (RULED #766/#767, 2026-08-10): true iff every
// observed cell's re-synthesis reproduces the stored leaf byte-for-byte — no
// type widening ever occurred and no coerced source (decimal→float,
// temporal→string, …) contributed. Only exact columns may answer query
// pushdown (Q6); non-exact columns still serve the external-analytics
// projection (the projection is redundant — __cx_doc is the exact source).
struct ColumnarFieldSpec {
	name      string
	type_name string // 'int' | 'float' | 'bool' | 'string'
	exact     bool
}

// ColumnarSchemaInfo is the schema pass's full derivation: the promotable
// column specs plus the `deep` name set — names occurring as a doc ROOT or
// deeper than depth 1 anywhere in the corpus. A first path segment in `deep`
// fails Q6's occurs-only-top-level precondition: a descendant query on it
// could match nodes no column carries, so the pushdown declines.
// `tops` is every top-level field name observed, promoted or not (a part's
// summary carries it, so the parts' union can tell a field a part lacks from
// one it holds unpromoted).
struct ColumnarSchemaInfo {
	specs []ColumnarFieldSpec
	deep  map[string]bool
	tops  map[string]bool
	// name_lookups — the string-keyed `name_at` lookups the pass made
	// (cx-platform-store#29: same-shape rows reuse the previous row's)
	name_lookups int
}

// ColumnarLeaf is one observed scalar-leaf value with its projection typing:
// `token` = the column type this value contributes, `native` = re-synthesis
// from the projected cell reproduces the stored leaf byte-for-byte (decimal→
// float and temporal/bigint→string projections are coerced, never native —
// Q2, RULED #766).
struct ColumnarLeaf {
	val    cx.ScalarValue
	token  string // 'int' | 'float' | 'bool' | 'string'
	native bool
}

// store_columnar_leaf_of maps a ScalarNode to its column contribution.
fn store_columnar_leaf_of(sn cx.ScalarNode) ColumnarLeaf {
	v := sn.value
	match sn.data_type {
		.int_type {
			if v.is_int() {
				return ColumnarLeaf{cx.sv_of(v.int_value()), 'int', true}
			}
		}
		.float_type {
			if v.is_float() {
				return ColumnarLeaf{cx.sv_of(v.float_value()), 'float', true}
			}
		}
		.bool_type {
			if v.is_bool() {
				return ColumnarLeaf{cx.sv_of(v.bool_value()), 'bool', true}
			}
		}
		.string_type {
			if v.is_string() {
				return ColumnarLeaf{cx.sv_of(v.string_value()), 'string', true}
			}
		}
		.decimal_type {
			// RULED #766: decimal → float column (the analytics interop type);
			// coerced — the scale-preserving text does not round-trip through
			// f64, so the column is never exact.
			if v.is_string() {
				return ColumnarLeaf{cx.sv_of(v.string_value().f64()), 'float', false}
			}
			if v.is_float() {
				return ColumnarLeaf{cx.sv_of(v.float_value()), 'float', false}
			}
		}
		else {}
	}
	// Every other kind (bigint / date / datetime / bytes / duration / null …)
	// projects as its canonical text — coerced, never exact.
	return ColumnarLeaf{cx.sv_of(cx.scalar_value_str_public(v)), 'string', false}
}

// store_columnar_leaf_token — store_columnar_leaf_of's (token, native) without
// its value: the schema pass reads only these (cx-platform-store#29). It
// answers what store_columnar_leaf_of answers, case for case.
fn store_columnar_leaf_token(sn cx.ScalarNode) (string, bool) {
	v := sn.value
	match sn.data_type {
		.int_type {
			if v.is_int() {
				return 'int', true
			}
		}
		.float_type {
			if v.is_float() {
				return 'float', true
			}
		}
		.bool_type {
			if v.is_bool() {
				return 'bool', true
			}
		}
		.string_type {
			if v.is_string() {
				return 'string', true
			}
		}
		.decimal_type {
			if v.is_string() || v.is_float() {
				return 'float', false
			}
		}
		else {}
	}
	return 'string', false
}

// Column-shape codes for a top-level document field (one-pass classification —
// V autofree frees a sum-type loop var after a single by-value call, so a node is
// handed to exactly one classifier).
const col_shape_nonelem = -1 // a bare scalar body etc. — not a named field
const col_shape_scalar = 0   // `[name <scalar>]` — a depth-1 scalar column
const col_shape_record = 1   // `[name [sub <scalar>]…]` — a FLAT scalar sub-record
const col_shape_complex = 2  // deeper-nested / attributed / mixed — stays in __cx_doc

// store_columnar_scalar_leaf classifies a node as a `[name <scalar>]` leaf in ONE
// pass: (name, is-scalar-leaf, typed leaf). name is '' for a non-element.
// ScalarNode carries numbers/typed; TextNode is the string/atom leaf (native —
// the cell text reproduces the leaf verbatim).
fn store_columnar_scalar_leaf(n cx.Node) (string, bool, ColumnarLeaf) {
	if n.is_element() {
		name := n.element().name
		if n.element().attrs.len == 0 && n.element().items.len == 1 {
			item := n.element().items[0]
			if item.is_scalar_node() {
				return name, true, store_columnar_leaf_of(item.scalar_node())
			}
			if item.is_text_node() {
				return name, true, ColumnarLeaf{cx.sv_of(item.text_node().value), 'string', true}
			}
		}
		return name, false, ColumnarLeaf{}
	}
	return '', false, ColumnarLeaf{}
}

// store_columnar_child_shape classifies one top-level document field in a single
// pass: its name, its shape (scalar / flat-record / complex), the scalar value (for
// a scalar field), and the flat sub-record's (sub-name, sub-value) pairs (for a
// record). A field promotes to a column only as a depth-1 scalar (`name`) or a
// one-level FLATTENED record (`name.sub`, all subs scalar leaves); anything deeper,
// attributed, or mixed is `complex` and rides losslessly in __cx_doc (spec §5
// totality; G3-Q2=a one-level-nested promotion realized as column flattening, the
// standard analytics-columnar form — typed, pushdown-able, DuckDB/pandas-clean).
fn store_columnar_child_shape(n cx.Node) (string, int, ColumnarLeaf, []string, []ColumnarLeaf) {
	if n.is_element() {
		name := n.element().name
		if n.element().attrs.len != 0 {
			return name, col_shape_complex, ColumnarLeaf{}, []string{}, []ColumnarLeaf{}
		}
		// scalar leaf?
		if n.element().items.len == 1 {
			item := n.element().items[0]
			if item.is_scalar_node() {
				return name, col_shape_scalar, store_columnar_leaf_of(item.scalar_node()), []string{}, []ColumnarLeaf{}
			}
			if item.is_text_node() {
				return name, col_shape_scalar, ColumnarLeaf{cx.sv_of(item.text_node().value), 'string', true}, []string{}, []ColumnarLeaf{}
			}
		}
		// flat scalar sub-record? every child must itself be a scalar leaf
		// (one level deep, no deeper nesting) — and no DUPLICATE sub-name
		// (RULED #767: a column holds one cell; duplicates cannot round-trip).
		if n.element().items.len >= 1 {
			mut sn := []string{cap: n.element().items.len}
			mut sv := []ColumnarLeaf{cap: n.element().items.len}
			mut flat := true
			for c in n.element().items {
				cname, ok, leaf := store_columnar_scalar_leaf(c)
				if !ok || cname == '' || cname in sn {
					flat = false
					break
				}
				sn << cname
				sv << leaf
			}
			if flat && sn.len > 0 {
				return name, col_shape_record, ColumnarLeaf{}, sn, sv
			}
		}
		return name, col_shape_complex, ColumnarLeaf{}, []string{}, []ColumnarLeaf{}
	}
	return '', col_shape_nonelem, ColumnarLeaf{}, []string{}, []ColumnarLeaf{}
}

// store_columnar_unify_type widens two observed type tokens for one field to a
// column type that can carry both: int+float → float; anything else mixed →
// string (the scalar's canonical text), which is always representable.
fn store_columnar_unify_type(cur string, tok string) string {
	if cur == '' {
		return tok
	}
	if cur == tok {
		return cur
	}
	if (cur == 'int' || cur == 'float') && (tok == 'int' || tok == 'float') {
		return 'float'
	}
	return 'string'
}

// store_columnar_collect_deep records every element name occurring as the doc
// ROOT (depth 0) or deeper than depth 1 — the Q6 occurs-only-top-level
// precondition's complement (#767/#768).
fn store_columnar_collect_deep(node cx.Node, depth int, mut deep map[string]bool) {
	if node.is_element() {
		if depth != 1 {
			deep[node.element().name] = true
		}
		for c in node.element().items {
			store_columnar_collect_deep(c, depth + 1, mut deep)
		}
	}
}

// store_columnar_schema derives the SOUND promotable column schema over the live
// collection (spec §5: schema = union, nullable; G3-Q2=a one-level promotion via
// column FLATTENING). A top-level field is promotable as a depth-1 scalar column
// (`name`) iff it is a scalar leaf in EVERY doc that has it, or as FLATTENED depth-2
// columns (`name.sub`) iff it is a flat scalar sub-record in every doc that has it.
// A name observed in MORE THAN ONE shape (scalar vs record), or ever complex
// (deeper-nested / attributed / mixed), is NOT promoted — so a column null ⟺ the
// PATH is absent, which keeps predicate pushdown EXACT. Non-promoted structure
// rides losslessly in __cx_doc (totality). Columns are sorted for a reproducible
// file (spec §5).
fn store_columnar_schema(ms &MemStore) []ColumnarFieldSpec {
	return store_columnar_schema_info(ms).specs
}

// store_columnar_schema_info derives the schema of the store's hot docs —
// the whole collection over s3 and on a single-file table, the records since
// the last commit on a table with parts.
fn store_columnar_schema_info(ms &MemStore) ColumnarSchemaInfo {
	mut bodies := []string{cap: ms.doc_order.len}
	for h in ms.doc_order {
		if h.starts_with('code:') {
			continue
		}
		bodies << ms.docs[h] or { continue }
	}
	return store_columnar_schema_info_of(bodies)
}

// store_columnar_schema_info_of derives the schema of the documents `bodies`
// (one part's, or the hot docs').
fn store_columnar_schema_info_of(bodies []string) ColumnarSchemaInfo {
	return store_columnar_schema_info_docs(store_columnar_parse_all(bodies))
}

// store_columnar_parse_all parses each body once (cx-platform-store#26: the
// schema's two passes and the part's cells read the same parse); a body that
// does not parse is an empty document, which every pass skips
fn store_columnar_parse_all(bodies []string) []cx.Document {
	mut docs := []cx.Document{cap: bodies.len}
	for body in bodies {
		docs << cx.parse(body) or { cx.Document{} }
	}
	return docs
}

// ColumnarPathObs — one promotable path's observations over a part's
// documents: its union type ('' before the first leaf) and its Q2 exactness
// bit (every leaf native and every leaf of one type)
struct ColumnarPathObs {
	path string
mut:
	typ   string
	exact bool = true
}

// ColumnarNameObs — one top-level field name's observations over a part's
// documents: the OR of its shapes (1 << shape), the last document holding it
// (index + 1), its scalar leaves' path observation, and its flat-record
// sub-paths' (first-seen order, found by sub-name)
struct ColumnarNameObs {
	name string
mut:
	shapes  int
	seen_at int
	scalar  ColumnarPathObs
	subs    []ColumnarPathObs
	sub_at  map[string]int
}

// store_columnar_observe — a path's (union type, exactness) after one more
// leaf: the type widens (store_columnar_unify_type); the column stays exact
// only while every leaf is native and of the one type so far
fn store_columnar_observe(o ColumnarPathObs, leaf ColumnarLeaf) ColumnarPathObs {
	return store_columnar_observe_tok(o, leaf.token, leaf.native)
}

// store_columnar_observe_tok — store_columnar_observe of a leaf given by its
// type token and nativeness alone (cx-platform-store#29)
fn store_columnar_observe_tok(o ColumnarPathObs, token string, native bool) ColumnarPathObs {
	return ColumnarPathObs{
		path:  o.path
		typ:   store_columnar_unify_type(o.typ, token)
		exact: o.exact && native && (o.typ == '' || o.typ == token)
	}
}

// store_columnar_spec_add appends the path observation `o` as a column spec,
// or folds it into the spec already named `o.path` (a scalar field whose name
// is a record's `name.sub` path): the union of both types, exact only when
// both are and of one type
fn store_columnar_spec_add(mut specs []ColumnarFieldSpec, mut spec_at map[string]int, o ColumnarPathObs) {
	if k := spec_at[o.path] {
		prev := specs[k]
		specs[k] = ColumnarFieldSpec{
			name:      o.path
			type_name: store_columnar_unify_type(prev.type_name, o.typ)
			exact:     prev.exact && o.exact && prev.type_name == o.typ
		}
		return
	}
	spec_at[o.path] = specs.len
	specs << ColumnarFieldSpec{
		name:      o.path
		type_name: o.typ
		exact:     o.exact
	}
}

// store_columnar_obs_slot — the schema pass's observation index of field
// `name` at child position `ci`: the previous document's at that position when
// it held the same name, else one `name_at` lookup (the second answer: true),
// adding the name's observation when it is new, remembered for the next row
fn store_columnar_obs_slot(mut obs []ColumnarNameObs, mut name_at map[string]int, mut pos_name []string, mut pos_k []int, ci int, name string) (int, bool) {
	if ci < pos_name.len && pos_name[ci] == name {
		return pos_k[ci], false
	}
	mut k := name_at[name] or { -1 }
	if k < 0 {
		k = obs.len
		name_at[name] = k
		obs << ColumnarNameObs{
			name:   name
			scalar: ColumnarPathObs{
				path: name
			}
		}
	}
	for pos_name.len <= ci {
		pos_name << ''
		pos_k << -1
	}
	pos_name[ci] = name
	pos_k[ci] = k
	return k, true
}

// store_columnar_schema_info_docs derives the schema of parsed documents in
// one pass over their top-level fields, each field classified once and found
// by one map lookup (cx-platform-store#29; it was two passes, each field
// classified twice and three to eight map operations a field). Per name it
// keeps the OR of its observed shapes, and per promotable path the union type
// and the exactness bit; a name promotes when it is a scalar leaf in every
// document holding it (`name`) or a flat scalar sub-record in every one
// (`name.sub`). A reserved-name collision and a DUPLICATED top-level name (the
// same name twice in one document — RULED #767: a column holds one cell) mark
// the name complex, so it never promotes. The same pass collects the `deep`
// name set (root names + names deeper than depth 1) for Q6's
// occurs-only-top-level precondition.
fn store_columnar_schema_info_docs(docs []cx.Document) ColumnarSchemaInfo {
	mut deep := map[string]bool{}
	mut name_at := map[string]int{}
	mut obs := []ColumnarNameObs{}
	mut lookups := 0
	// the previous document's name at each child position and its obs index:
	// a document repeating the previous one's names in order skips `name_at`
	mut pos_name := []string{}
	mut pos_k := []int{}
	for di, doc in docs {
		if doc.elements.len == 0 {
			continue
		}
		root := doc.elements[0]
		store_columnar_collect_deep(root, 0, mut deep)
		if !root.is_element() {
			continue
		}
		for ci, child in root.element().items {
			// a `[name 'text']` / `[name <scalar>]` field, the common one, is
			// classified in place by its leaf's type token, without
			// store_columnar_child_shape's empty sub-name and sub-value arrays:
			// an empty array literal allocates its data under the collector, so
			// they were two heap objects a field, ~126 B a row of the bulk-load
			// fields shape (cx-platform-store#29). Every other field goes
			// through child_shape.
			if child.is_element() && child.element().attrs.len == 0
				&& child.element().items.len == 1 {
				item := child.element().items[0]
				if item.is_text_node() || item.is_scalar_node() {
					fname := child.element().name
					mut tok := 'string'
					mut nat := true
					if item.is_scalar_node() {
						tok, nat = store_columnar_leaf_token(item.scalar_node())
					}
					k, looked := store_columnar_obs_slot(mut obs, mut name_at, mut pos_name, mut
						pos_k, ci, fname)
					if looked {
						lookups++
					}
					if fname == store_columnar_reserved_key || fname == store_columnar_reserved_doc
						|| obs[k].seen_at == di + 1 {
						obs[k].shapes |= 1 << col_shape_complex
						continue
					}
					obs[k].seen_at = di + 1
					obs[k].shapes |= 1 << col_shape_scalar
					obs[k].scalar = store_columnar_observe_tok(obs[k].scalar, tok, nat)
					continue
				}
			}
			name, shape, leaf, sn, sv := store_columnar_child_shape(child)
			if name == '' {
				continue
			}
			k, looked :=
				store_columnar_obs_slot(mut obs, mut name_at, mut pos_name, mut pos_k, ci, name)
			if looked {
				lookups++
			}
			if name == store_columnar_reserved_key || name == store_columnar_reserved_doc
				|| obs[k].seen_at == di + 1 {
				obs[k].shapes |= 1 << col_shape_complex
				continue
			}
			obs[k].seen_at = di + 1
			obs[k].shapes |= 1 << shape
			if shape == col_shape_scalar {
				obs[k].scalar = store_columnar_observe(obs[k].scalar, leaf)
			} else if shape == col_shape_record {
				for i, subn in sn {
					mut j := obs[k].sub_at[subn] or { -1 }
					if j < 0 {
						j = obs[k].subs.len
						obs[k].sub_at[subn] = j
						obs[k].subs << ColumnarPathObs{
							path: '${name}.${subn}'
						}
					}
					obs[k].subs[j] = store_columnar_observe(obs[k].subs[j], sv[i])
				}
			}
		}
	}
	scalar_only := 1 << col_shape_scalar
	record_only := 1 << col_shape_record
	mut specs := []ColumnarFieldSpec{}
	mut spec_at := map[string]int{}
	mut tops := map[string]bool{}
	for o in obs {
		tops[o.name] = true
		if o.shapes == scalar_only {
			store_columnar_spec_add(mut specs, mut spec_at, o.scalar)
		} else if o.shapes == record_only {
			for p in o.subs {
				store_columnar_spec_add(mut specs, mut spec_at, p)
			}
		}
	}
	specs.sort(a.name < b.name)
	return ColumnarSchemaInfo{
		specs:        specs
		deep:         deep
		tops:         tops
		name_lookups: lookups
	}
}

// store_columnar_coerce_cell projects a field's scalar value into its unified
// column type. int/float/bool columns carry the native scalar (int widened to
// float as needed); a string column carries the scalar's canonical text.
fn store_columnar_coerce_cell(v cx.ScalarValue, type_name string) cx.TableCellValue {
	match type_name {
		'int' {
			if v.is_int() {
				return cx.TableCellValue(v.int_value())
			}
		}
		'float' {
			if v.is_float() {
				return cx.TableCellValue(v.float_value())
			}
			if v.is_int() {
				return cx.TableCellValue(f64(v.int_value()))
			}
		}
		'bool' {
			if v.is_bool() {
				return cx.TableCellValue(v.bool_value())
			}
		}
		else {
			return cx.TableCellValue(cx.scalar_value_str_public(v))
		}
	}
	return cx.TableCellValue(cx.NullValue{})
}

// store_columnar_row_cells builds the promoted-column cells for one doc: each
// field's scalar value coerced to its column type, or null when the doc lacks it.
fn store_columnar_row_cells(body string, fields []ColumnarFieldSpec) []cx.TableCellValue {
	return store_columnar_row_cells_doc(cx.parse(body) or { cx.Document{} }, fields)
}

// store_columnar_row_cells_doc — store_columnar_row_cells of a parsed doc
fn store_columnar_row_cells_doc(doc cx.Document, fields []ColumnarFieldSpec) []cx.TableCellValue {
	return store_columnar_row_cells_at(doc, fields, store_columnar_field_index(fields))
}

// store_columnar_field_index — each column's index in `fields`, by its name
fn store_columnar_field_index(fields []ColumnarFieldSpec) map[string]int {
	mut at := map[string]int{}
	for i, f in fields {
		at[f.name] = i
	}
	return at
}

// store_columnar_row_cells_at — store_columnar_row_cells_doc with the columns'
// index `at` built once a part: each field's value is written at its column,
// the last of a repeated name winning, every other cell null — no map of the
// document's values a row (cx-platform-store#29)
fn store_columnar_row_cells_at(doc cx.Document, fields []ColumnarFieldSpec, at map[string]int) []cx.TableCellValue {
	mut out := []cx.TableCellValue{cap: fields.len}
	store_columnar_row_cells_into(mut out, doc, fields, at, cx.TableCellValue(cx.NullValue{}))
	return out
}

// store_columnar_text_cell — store_columnar_coerce_cell of a string leaf
// `text` (a text item): its text in a string column, null in a typed one
fn store_columnar_text_cell(text string, type_name string, null cx.TableCellValue) cx.TableCellValue {
	return match type_name {
		'int', 'float', 'bool' { null }
		else { cx.TableCellValue(text) }
	}
}

// store_columnar_row_cells_into appends a document's fields.len promoted cells
// to `out` (a part's row, after its key and body cells): each field's value at
// its column, the last of a repeated name winning, every other cell `null` —
// the one null value of the part. A `[name <scalar>]` field is read in place;
// only a sub-record goes through store_columnar_child_shape
// (cx-platform-store#29: no cell array and no shape tuple a row)
fn store_columnar_row_cells_into(mut out []cx.TableCellValue, doc cx.Document, fields []ColumnarFieldSpec, at map[string]int, null cx.TableCellValue) {
	base := out.len
	for _ in 0 .. fields.len {
		out << null
	}
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return
	}
	for child in doc.elements[0].element().items {
		if !child.is_element() {
			continue
		}
		el := child.element()
		if el.attrs.len == 0 && el.items.len == 1 {
			item := el.items[0]
			if item.is_text_node() {
				if k := at[el.name] {
					out[base + k] = store_columnar_text_cell(item.text_node().value,
						fields[k].type_name, null)
				}
				continue
			}
			if item.is_scalar_node() {
				if k := at[el.name] {
					leaf := store_columnar_leaf_of(item.scalar_node())
					out[base + k] = store_columnar_coerce_cell(leaf.val, fields[k].type_name)
				}
				continue
			}
		}
		name, shape, _, sn, sv := store_columnar_child_shape(child)
		if shape == col_shape_record {
			for i, subn in sn {
				if k := at['${name}.${subn}'] {
					out[base + k] = store_columnar_coerce_cell(sv[i].val, fields[k].type_name)
				}
			}
		}
	}
}

// ColumnarCell is one promoted cell of the row being written, before its
// column's type is applied: absent (null), a text item, or a scalar leaf.
struct ColumnarCell {
mut:
	kind u8 // 0 absent, 1 text, 2 scalar
	text string
	val  cx.ScalarValue
}

// ColumnarRowPos — the column of each child position of the previous row a
// part's fill saw (names[i] at position i, ks[i] its column or -1), so a row
// whose field names repeat the previous row's in order finds its columns
// without the string-keyed `at` map (cx-platform-store#29); `lookups` counts
// the map lookups made
struct ColumnarRowPos {
mut:
	names   []string
	ks      []int
	lookups int
}

// store_columnar_pos_at — the column of field `name` at child position `ci`
// (-1 when no column): the previous row's answer when it held the same name
// there, else one `at` lookup, remembered for the next row
fn store_columnar_pos_at(mut pos ColumnarRowPos, ci int, name string, at map[string]int) int {
	if ci < pos.names.len && pos.names[ci] == name {
		return pos.ks[ci]
	}
	pos.lookups++
	k := at[name] or { -1 }
	for pos.names.len <= ci {
		pos.names << ''
		pos.ks << -1
	}
	pos.names[ci] = name
	pos.ks[ci] = k
	return k
}

// store_columnar_column_kind — a promoted column's Arrow kind: the data-bin
// path's column type (int64 / float64 / bool / utf8 for 'string')
fn store_columnar_column_kind(type_name string) arrow.TableColumnKind {
	return match type_name {
		'int' { .int64 }
		'float' { .float64 }
		'bool' { .boolean }
		else { .utf8 }
	}
}

// store_columnar_columns builds a part's columns in place (cx-platform-store#29,
// store.md §8 Layout): `__cx_key`, `__cx_doc`, then each promoted field's
// column, a row per document, every cell the one store_columnar_row_cells_into
// gives — the field's value coerced to its column's type, the last of a
// repeated name winning, null when the document lacks it or the type does not
// take it. No table of cells and no data-bin encoding: the file written from
// it is the one store_columnar_frame_docs' bytes give. The caller frees it.
fn store_columnar_columns(keys []string, bodies []string, docs []cx.Document, fields []ColumnarFieldSpec) !&arrow.TableColumns {
	mut names := [store_columnar_reserved_key, store_columnar_reserved_doc]
	mut kinds := [arrow.TableColumnKind.utf8, .utf8]
	for f in fields {
		names << f.name
		kinds << store_columnar_column_kind(f.type_name)
	}
	mut t := arrow.new_table_columns('cxstore_columnar', names, kinds, 0)!
	store_columnar_columns_fill(mut t, keys, bodies, docs, fields) or {
		t.free()
		return err
	}
	return t
}

fn store_columnar_columns_fill(mut t arrow.TableColumns, keys []string, bodies []string, docs []cx.Document, fields []ColumnarFieldSpec) ! {
	at := store_columnar_field_index(fields)
	mut cells := []ColumnarCell{len: fields.len}
	mut pos := ColumnarRowPos{}
	for i, h in keys {
		t.put_str(0, h)!
		t.put_str(1, bodies[i])!
		if fields.len > 0 {
			store_columnar_cells_of(mut cells, &docs[i], at, mut pos)
			for k, f in fields {
				store_columnar_put_cell(mut t, 2 + k, cells[k], f.type_name)!
			}
		}
		t.end_row()!
	}
}

// store_columnar_cells_of fills `cells` (one a promoted column) with a
// document's fields, as store_columnar_row_cells_into reads them. The
// document is read where it lies (`&`): by value, each call heap-copied its
// 272 bytes (cx-platform-store#29, the 11-23 symbol profile)
fn store_columnar_cells_of(mut cells []ColumnarCell, doc &cx.Document, at map[string]int, mut pos ColumnarRowPos) {
	for k in 0 .. cells.len {
		cells[k].kind = 0
	}
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return
	}
	for ci, child in doc.elements[0].element().items {
		if !child.is_element() {
			continue
		}
		el := child.element()
		if el.attrs.len == 0 && el.items.len == 1 {
			item := el.items[0]
			if item.is_text_node() {
				k := store_columnar_pos_at(mut pos, ci, el.name, at)
				if k >= 0 {
					cells[k] = ColumnarCell{
						kind: 1
						text: item.text_node().value
					}
				}
				continue
			}
			if item.is_scalar_node() {
				k := store_columnar_pos_at(mut pos, ci, el.name, at)
				if k >= 0 {
					cells[k] = ColumnarCell{
						kind: 2
						val:  store_columnar_leaf_of(item.scalar_node()).val
					}
				}
				continue
			}
		}
		name, shape, _, sn, sv := store_columnar_child_shape(child)
		if shape == col_shape_record {
			for i, subn in sn {
				if k := at['${name}.${subn}'] {
					cells[k] = ColumnarCell{
						kind: 2
						val:  sv[i].val
					}
				}
			}
		}
	}
}

// store_columnar_put_cell appends one promoted cell to column j of type
// `type_name`: store_columnar_text_cell of a text item, store_columnar_coerce_cell
// of a scalar, null when absent
fn store_columnar_put_cell(mut t arrow.TableColumns, j int, c ColumnarCell, type_name string) ! {
	if c.kind == 1 {
		match type_name {
			'int', 'float', 'bool' { t.put_null(j) }
			else { t.put_str(j, c.text)! }
		}
		return
	}
	if c.kind == 2 {
		v := c.val
		match type_name {
			'int' {
				if v.is_int() {
					t.put_int(j, v.int_value())
					return
				}
			}
			'float' {
				if v.is_float() {
					t.put_float(j, v.float_value())
					return
				}
				if v.is_int() {
					t.put_float(j, f64(v.int_value()))
					return
				}
			}
			'bool' {
				if v.is_bool() {
					t.put_bool(j, v.bool_value())
					return
				}
			}
			else {
				t.put_str(j, cx.scalar_value_str_public(v))!
				return
			}
		}
	}
	t.put_null(j)
}

// store_columnar_write_columns writes a part's columns (store_columnar_columns)
// to `path` in `encoding`, and frees them
fn store_columnar_write_columns(mut t arrow.TableColumns, path string, encoding string) ! {
	defer {
		t.free()
	}
	$if cx_arrow_files ? {
		match encoding {
			'arrow-ipc' { arrow.write_ipc_columns(mut t, path)! }
			else { arrow.write_parquet_columns(mut t, path)! } // 'parquet' default
		}
		return
	}
	return store_columnar_missing_arrow_files()
}

// store_columnar_frame assembles the documents `bodies` under their `keys` into
// a CXCol table Document and returns its framed bytes. Columns: the two
// reserved columns __cx_key + __cx_doc, then the promoted scalar field columns
// (the pushdown projection — redundant with __cx_doc, never the
// reconstruction source). The data-bin path: a part and the s3 object are
// written from store_columnar_columns (cx-platform-store#29), whose file is
// the one these bytes give through store_columnar_write_file — the tests hold
// the two to that.
fn store_columnar_frame(keys []string, bodies []string, fields []ColumnarFieldSpec, compression string) ![]u8 {
	return store_columnar_frame_docs(keys, bodies, if fields.len > 0 {
		store_columnar_parse_all(bodies)
	} else {
		[]cx.Document{}
	}, fields, compression)
}

// store_columnar_frame_docs — store_columnar_frame over the bodies' parses
fn store_columnar_frame_docs(keys []string, bodies []string, docs []cx.Document, fields []ColumnarFieldSpec, compression string) ![]u8 {
	mut cols := [
		cx.TableColumn{
			name:      store_columnar_reserved_key
			type_name: 'string'
		},
		cx.TableColumn{
			name:      store_columnar_reserved_doc
			type_name: 'string'
		},
	]
	for f in fields {
		cols << cx.TableColumn{
			name:      f.name
			type_name: f.type_name
		}
	}
	mut rows := [][]cx.TableCellValue{cap: keys.len}
	at := store_columnar_field_index(fields)
	null := cx.TableCellValue(cx.NullValue{})
	for i, h in keys {
		mut row := []cx.TableCellValue{cap: 2 + fields.len}
		row << cx.TableCellValue(h)
		row << cx.TableCellValue(bodies[i])
		if fields.len > 0 {
			store_columnar_row_cells_into(mut row, docs[i], fields, at, null)
		}
		rows << row
	}
	mut td := &cx.TableData{
		cols: cols
		rows: rows
	}
	root := cx.mk_element(cx.Element{
		name:  'cxstore_columnar'
		table: td
	})
	doc := cx.Document{
		elements: [root]
	}
	return cx.emit_data_bin_chunked(doc, cx.ChunkedEmitOptions{
		compress: store_columnar_compress_mode(compression)
	})!
}

// store_columnar_temp_path is a process-unique scratch path for the arrow bridge
// (which is path-based) when the durable substrate is s3 (bytes, not a path).
fn store_columnar_temp_path(ms &MemStore, tag string) string {
	ext := if ms.encoding == 'arrow-ipc' { 'arrow' } else { 'parquet' }
	safe := ms.columnar_s3_key.replace('/', '_')
	return os.join_path(os.temp_dir(), 'cxcol_${tag}_${os.getpid()}_${safe}.${ext}')
}

// store_columnar_append_delta appends `recs` (n records, the file:// index
// wire format) to the local store's delta log — the per-op durability point
// (cx-platform-store#14): the mutation is in the log before the op answers, at
// O(record) cost, in ONE write on the log's held descriptor flushed at the
// commit's level (cx-platform-store#31, W1-DUR). Once the log holds more than
// store_columnar_commit_recs records they are committed as a part
// (cx-platform-store#26 slice 3), so the hot tier stays bounded. A write
// failure propagates, as a commit's does.
fn store_columnar_append_delta(mut ms MemStore, recs string, n int) ! {
	if ms.read_only {
		return
	}
	delta := store_col_root(ms) + store_columnar_delta_suffix
	store_rec_log_append(mut ms, delta, recs) or {
		// a torn record is cut back, as the file:// index's is (store_append_file_now): the next
		// append behind it would be lost to a replay, which stops there
		// (https://github.com/cx-home/cx-platform-store/issues/220)
		t := ms.rec_log.torn_from()
		if t >= 0 {
			os.truncate(delta, u64(t)) or {}
		}
		ms.rec_log.close()
		return error('columnar ${ms.url}: delta log append failed: ${err.msg()}')
	}
	// the strongest level a record of the log was flushed at: the commit that
	// lands them removes the log, so its seal flushes at least as strongly
	ms.columnar_delta_level = if ms.columnar_delta_recs == 0 {
		ms.rec_log.level
	} else {
		cxstore.durability_strongest(ms.columnar_delta_level, ms.rec_log.level)
	}
	ms.columnar_delta_recs += n
	if ms.columnar_delta_recs > store_columnar_commit_recs {
		store_columnar_commit(mut ms)!
	}
}

// store_columnar_flush lands the store's state: a local table commits the
// records since its last commit as a part (store_columnar_commit); over s3 the
// whole collection is written as the one object (and the alias sidecar
// object). A write failure PROPAGATES (`!`, matching store_persist): the
// in-process state stays authoritative for the open handle and the triggering
// op raises instead of acknowledging an un-landed write. read_only stores
// never flush.
fn store_columnar_flush(mut ms MemStore) ! {
	if ms.read_only {
		return
	}
	if ms.columnar_s3 != none {
		store_columnar_s3_cache_init(mut ms)!
	}
	if ms.col != unsafe { nil } {
		store_columnar_commit(mut ms)!
	}
}

// store_columnar_alias_text serializes the alias map to the sidecar wire form
// (always emits the header so an empty map supersedes a prior sidecar).
fn store_columnar_alias_text(ms &MemStore) string {
	mut sb := strings.new_builder(256)
	sb.write_string('CXSTORE-ALIASES\tv1\n')
	for a in ms.alias_order {
		hash := ms.aliases[a]
		sb.write_string('A\t${a.len}\t${hash}\n')
		sb.write_string(a)
		sb.write_string('\n')
	}
	return sb.str()
}

// store_columnar_find_nl — index of the next `\n` at/after `start`, -1 when
// none. (Was the stdlib_store `store_find_nl` helper; a later refactor
// removed it with its stdlib callers, leaving THIS pack — never compiled by
// the default gates — as the sole caller: #744, the columnar backend dead
// on arrival post-I3. Restored here with its one consumer, pack-gated.)
fn store_columnar_find_nl(s string, start int) int {
	for j := start; j < s.len; j++ {
		if s[j] == `\n` {
			return j
		}
	}
	return -1
}

// store_columnar_apply_alias_text replays a sidecar wire form into ms.aliases.
fn store_columnar_apply_alias_text(mut ms MemStore, content string) {
	n := content.len
	hnl := store_columnar_find_nl(content, 0)
	if hnl < 0 {
		return
	}
	mut i := hnl + 1
	for i < n {
		le := store_columnar_find_nl(content, i)
		if le < 0 {
			break
		}
		line := content[i..le]
		i = le + 1
		parts := line.split('\t')
		if parts.len < 3 || parts[0] != 'A' {
			break
		}
		alen := parts[1].int()
		hash := parts[2]
		if i + alen > n {
			break
		}
		name := content[i..i + alen]
		i += alen + 1
		if name !in ms.aliases {
			ms.alias_order << name
		}
		ms.aliases[name] = hash
	}
}

// store_columnar_load_s3 reads the s3 object (if present) into ms.docs /
// doc_order through store_columnar_load_rows, then the alias sidecar object.
// An absent object is an empty store, not an error.
fn store_columnar_load_s3(mut ms MemStore) ! {
	mut s3 := ms.columnar_s3 or { return }
	store_columnar_s3_cache_init(mut ms)!
	root := ms.columnar_cache
	dir := os.dir(root)
	key := ms.columnar_s3_key
	st, body, ok := s3.fetch('GET', key + store_columnar_manifest_suffix)
	if !ok {
		return error('columnar s3 fetch failed')
	}
	if st == 200 {
		text := body.bytestr()
		for nm in store_columnar_s3_named(text, store_columnar_ext(ms)) {
			obj := key + nm[store_columnar_s3_base.len..]
			st2, b2, ok2 := s3.fetch('GET', obj)
			if !ok2 || st2 != 200 {
				return error('columnar s3 manifest names ${obj}, which is missing (status ${st2})')
			}
			os.write_file_array(os.join_path(dir, nm), b2) or {
				return error('columnar s3 cache write: ${err.msg()}')
			}
		}
		os.write_file(root + store_columnar_manifest_suffix, text) or {
			return error('columnar s3 cache write: ${err.msg()}')
		}
	} else if st == 404 {
		// a table written as ONE object (the earlier s3 layout): it opens as a
		// single-file table and converts at its first commit
		st3, b3, ok3 := s3.fetch('GET', key)
		if !ok3 || (st3 != 200 && st3 != 404) {
			return error('columnar s3 GET status ${st3}')
		}
		if st3 == 200 {
			os.write_file_array(root, b3) or { return error('columnar s3 cache write: ${err.msg()}') }
			st4, b4, ok4 := s3.fetch('GET', key + store_columnar_alias_suffix)
			if ok4 && st4 == 200 {
				os.write_file_array(root + store_columnar_alias_suffix, b4) or {
					return error('columnar s3 cache write: ${err.msg()}')
				}
			}
		}
	} else {
		return error('columnar s3 GET status ${st}')
	}
	store_columnar_load_local(mut ms)!
}

// store_columnar_load_local reads a local table: its manifest and levels
// (store_columnar_manifest_load), or a single-file table whole (its file and
// alias sidecar, into the hot tier — the first commit converts it), then the
// delta log over either.
fn store_columnar_load_local(mut ms MemStore) ! {
	if os.exists(store_col_root(ms) + store_columnar_manifest_suffix) {
		store_columnar_manifest_load(mut ms)!
	} else if os.exists(store_col_root(ms)) {
		ms.col.legacy = true
		framed := store_columnar_read_file(store_col_root(ms), ms.encoding) or {
			return error('columnar read failed (${ms.encoding}): ${err.msg()}')
		}
		store_columnar_load_rows(mut ms, framed)!
		store_columnar_load_aliases(mut ms)
	}
	store_columnar_load_delta(mut ms)!
	ms.columnar_pushdown = store_columnar_promoted_count(ms) > 0
}

// store_columnar_load_rows decodes a single-file table's framed bytes into
// ms.docs / doc_order, verifying each row's __cx_doc re-hashes to its __cx_key
// (spec §3 integrity; CXER1120 on mismatch — never a silent wrong doc).
fn store_columnar_load_rows(mut ms MemStore, framed []u8) ! {
	doc := cx.parse_data_bin(framed) or {
		return error('columnar data-bin decode failed: ${err.msg()}')
	}
	td := store_columnar_table_of(doc) or {
		return error('columnar file has no table payload')
	}
	key_idx, doc_idx := store_columnar_reserved_indices(td) or {
		return error('columnar table missing reserved ${store_columnar_reserved_key}/${store_columnar_reserved_doc} columns')
	}
	for row in td.rows {
		if key_idx >= row.len || doc_idx >= row.len {
			return error('columnar row has fewer cells than columns')
		}
		key := store_columnar_cell_str(row[key_idx])
		body := store_columnar_cell_str(row[doc_idx])
		// code: entries are verbatim source (not data docs) — keyed raw, not by a
		// canonical hash, so they skip the re-hash check (mirrors store_migrate).
		if !key.starts_with('code:') {
			rehash := cx.cx_text_hash(body) or {
				return error('rehash failed for ${key}: ${err.msg()}')
			}
			if rehash != key {
				return error('stored ${key} rehashes to ${rehash}')
			}
		}
		if key !in ms.docs {
			ms.docs[key] = body
			ms.doc_order << key
		}
	}
}

// store_columnar_load_delta replays the local store's delta log (if any) over
// the table just read (cx-platform-store#14), through the file:// index replay
// — docs, aliases, and their tombstones in log order, each against the hot
// tier and the levels. A torn tail record stops the replay and keeps every
// record before it.
fn store_columnar_load_delta(mut ms MemStore) ! {
	if ms.columnar_s3 != none || ms.root == '' {
		return
	}
	delta := store_col_root(ms) + store_columnar_delta_suffix
	if !os.exists(delta) {
		return
	}
	store_read_index(delta, mut ms) or {
		return error('columnar delta log replay failed: ${err.msg()}')
	}
	ms.columnar_delta_recs = ms.log_records
	ms.log_records = 0
}

// store_columnar_load_aliases replays the alias sidecar (file) or sidecar object
// (s3) into ms.aliases.
fn store_columnar_load_aliases(mut ms MemStore) {
	sidecar := store_col_root(ms) + store_columnar_alias_suffix
	if !os.exists(sidecar) {
		return
	}
	content := os.read_file(sidecar) or { return }
	store_columnar_apply_alias_text(mut ms, content)
}

// store_columnar_open_s3 opens a columnar document store backed by a single s3
// object (G3-Q5=b). The columnar file bytes are PUT/GET as one object at the URL
// path. The capability gate (`net`) was applied by the dispatcher.
fn store_columnar_open_s3(base_url string, encoding string, codec string, read_only bool, auth map[string]string, schema_text string) cx.Node {
	mut rb, errn, ok := store_remote_parse(base_url)
	if !ok {
		return errn
	}
	// store_remote_parse folds the whole URL path into rb.prefix (key-prefix
	// semantics); columnar stores ONE object AT the path. Recover it as the object
	// key and clear the prefix so the transport addresses the object directly.
	mut key := rb.prefix.trim_right('/')
	if key == '' {
		key = 'cxstore.parquet'
	}
	rb.prefix = ''
	enc := if encoding == '' { 'parquet' } else { encoding }
	comp := if codec == '' { 'zstd' } else { codec }
	// #891: s3 CAN participate in same-root sharing — the issue left that
	// open ("no local inode to key on — may need the bucket+key as the
	// identity"), and it does. endpoint + bucket + key is a stable identity
	// with the same meaning a path has locally, and the whole-object rewrite
	// that makes sharing necessary for columnar is if anything worse over s3:
	// a clobbering PUT is not even recoverable from a local temp file.
	share_root := store_share_root_s3(rb.endpoint, rb.bucket, key)
	if r := store_open_shared_or_conflict('columnar', share_root, read_only,
		'|document|${enc}|${comp}|${schema_text}')
	{
		return r
	}
	mut ms := &MemStore{
		url:             base_url
		backend:         'columnar'
		model:           'document'
		encoding:        enc
		compression:     comp
		read_only:       read_only
		is_open:         true
		op_lock:         sync.new_mutex()
		columnar_s3:     S3Transport(&S3HttpTransport{
			rb: rb
		})
		columnar_s3_key:      key
		columnar_s3_endpoint: rb.endpoint
		columnar_s3_bucket:   rb.bucket
		columnar_schema:      schema_text
	}
	store_columnar_load_s3(mut ms) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	id := store_register(ms)
	return store_handle_element(id, ms)
}

// store_columnar_table_of returns the single table-bodied root element's TableData
// from a parsed data-bin Document (the chunked reader wraps a named table under a
// 1-pair map, which parse_data_bin materializes back onto the element).
fn store_columnar_table_of(doc cx.Document) ?&cx.TableData {
	for el in doc.elements {
		if el.is_element() {
			if td := el.element().table_opt() {
				return td
			}
		}
	}
	return none
}

// store_columnar_reserved_indices locates the __cx_key / __cx_doc columns.
fn store_columnar_reserved_indices(td &cx.TableData) ?(int, int) {
	mut ki := -1
	mut di := -1
	for i, c in td.cols {
		if c.name == store_columnar_reserved_key {
			ki = i
		} else if c.name == store_columnar_reserved_doc {
			di = i
		}
	}
	if ki < 0 || di < 0 {
		return none
	}
	return ki, di
}

// store_columnar_cell_str extracts a cell's value as a string (the reserved
// columns are always string-typed; a non-string cell degrades to its V string
// form, which never happens for the reserved columns we write).
fn store_columnar_cell_str(cell cx.TableCellValue) string {
	return match cell {
		string { cell }
		i64 { cell.str() }
		f64 { cell.str() }
		bool { cell.str() }
		else { '' }
	}
}

// store_columnar_cell_to_node rebuilds a column cell as the leaf node a `[field
// value]` projection element carries: TextNode for strings, typed ScalarNode for
// numbers/bools.
fn store_columnar_cell_to_node(cell cx.TableCellValue) cx.Node {
	return match cell {
		string { cx.mk_text_node(cx.TextNode{
			value: cell
		}) }
		i64 { cx.mk_int(cell) }
		f64 { cx.mk_scalar(.float_type, cx.sv_of(cell)) }
		bool { cx.mk_scalar(.bool_type, cx.sv_of(cell)) }
		else { cx.mk_text_node(cx.TextNode{
			value: ''
		}) }
	}
}

// store_columnar_read_framed fetches the durable columnar payload as framed CXCol
// bytes — from the file (file substrate) or the single s3 object (s3) — without
// touching the in-memory docs. Used by the pushdown executor to read a column
// projection straight off the durable store. none when absent/unreadable.
fn store_columnar_read_framed(ms &MemStore) ?[]u8 {
	if mut s3 := ms.columnar_s3 {
		st, body, ok := s3.fetch('GET', ms.columnar_s3_key)
		if !ok || st != 200 {
			return none
		}
		tmp := store_columnar_temp_path(ms, 'q')
		mut f := os.create(tmp) or { return none }
		f.write(body) or {
			f.close()
			os.rm(tmp) or {}
			return none
		}
		f.close()
		fr := store_columnar_read_file(tmp, ms.encoding) or {
			os.rm(tmp) or {}
			return none
		}
		os.rm(tmp) or {}
		return fr
	}
	if store_col_root(ms) == '' || !os.exists(store_col_root(ms)) {
		return none
	}
	return store_columnar_read_file(store_col_root(ms), ms.encoding) or { return none }
}

// store_columnar_query_matches is the columnar PUSHDOWN executor for
// [$store:query] (spec Q6, exactness-gated — RULED #766/#767/#768,
// 2026-08-10). The pushdown answers exactly when its answer provably equals
// the row scan's: the DESCENDANT forms `//field` / `//parent/child` only
// (absolute/relative paths address the per-doc ROOT under document-node
// anchoring — not a column), the first segment's name occurs ONLY at top
// level (never a doc root, never deeper — else a descendant query could
// match nodes no column carries), and the answering column is
// exactness-marked (Q2: no widening, no coerced source — decimal-sourced
// float columns decline here and row-scan instead). It answers by reading
// ONLY that column + __cx_key from the file (parse_data_bin_projected — the
// other columns cursor-skip, never boxed; stream 17 W4, #710 item 2),
// returning the same (doc-hash, match) pairs the row scan produces, which
// the caller wraps into the L97 flat provenance relation — the #711
// shape-AND-answer parity contract.
//
// Final-step PREDICATES lower too (W4): a promoted+exact column's matched
// elements are shape-invariant BY PROMOTION — scalar leaves, no attrs, no
// element children, one fixed name — so the row scan's per-candidate
// store_elem_matches_predicates verdict is the SAME for every row. The
// executor evaluates that same function ONCE against the invariant shape:
// false ⇒ zero matches, true ⇒ every non-null row matches. The verdict is
// computed by the identical predicate engine the row scan uses (including
// its fail-closed arms), so parity holds by construction, not by a
// re-implementation. Likewise a trailing attribute axis (`/@x`): promoted
// leaves carry no attributes, so the answer is provably empty. Both arms
// run store_query_plan FIRST and return none on refusal — a path the row
// lane would refuse with CXER5012 is never answered here.
//
// Returns none on any failed precondition or a deeper path → the caller
// materializes rows from __cx_doc. This is the honest pushdown report:
// `some` means the column fast-path ran; `none` means full-scan fallback —
// never a fast WRONG answer and never a silent full-scan masquerading as
// pushdown.
// store_columnar_pred_invariant: a predicate whose verdict over a promoted
// leaf cannot depend on the leaf's value or row — attribute tests and
// compares, positions (one leaf per document), and and / or / not of those.
fn store_columnar_pred_invariant(e &cx.PredicateExpr) bool {
	match e.kind {
		.atom_test, .attr_test, .attr_compare, .int_position {
			return true
		}
		.bool_expr {
			for ch in e.children {
				if !store_columnar_pred_invariant(ch) {
					return false
				}
			}
			return e.children.len > 0
		}
		else {
			return false
		}
	}
}

fn store_columnar_query_matches(ms &MemStore, cxpath string) ?[]StoreQueryMatch {
	// cx-platform-store#26 slice 3: a table with parts answers from them
	// (store_columnar_parts_matches); a single-file table or an s3 object from
	// its one file.
	parts := ms.col != unsafe { nil } && !ms.col.legacy
	if parts && (ms.doc_order.len > 0 || ms.cold_dead.len > 0) {
		// documents since the last commit are not in the parts — the verb
		// paths commit first; a handle that cannot (read-only) row-scans.
		return none
	}
	if !parts && ms.columnar_delta_recs > 0 {
		// cx-platform-store#14: records past the file's snapshot sit in the
		// delta log — the file alone is not the collection.
		return none
	}
	target := cxpath.trim_space()
	if !target.starts_with('//') {
		// Absolute (`/x` = the root element) / relative forms are not
		// column-projectable — root names vary per doc.
		return none
	}
	// The SAME plan the row scan runs: a path it refuses (CXER5012) is
	// never answered from columns.
	attr_name, elem_path := store_query_split_attr(target)
	path, preds := store_query_plan(elem_path) or { return none }
	if path.form != cx.PathForm.descendant {
		return none
	}
	// Map a 1- or 2-step name path to a column: `//field` → `field`
	// (depth-1), `//parent/child` → `parent.child` (a FLATTENED
	// one-level-nested column, CHILD axis only — `//a//b` may match deeper
	// than the column carries). Deeper paths are not column-projectable.
	if path.steps.len < 1 || path.steps.len > 2 {
		return none
	}
	if path.steps.len == 2 && path.steps[1].axis != cx.PathAxis.child {
		return none
	}
	mut segs := []string{cap: path.steps.len}
	for st in path.steps {
		segs << st.node_test.trim_space()
	}
	mut col_name := segs[0]
	mut leaf_name := segs[0]
	if segs.len == 2 {
		col_name = '${segs[0]}.${segs[1]}'
		leaf_name = segs[1]
	}
	if '' in segs {
		return none
	}
	if col_name == store_columnar_reserved_key || col_name == store_columnar_reserved_doc {
		return none
	}
	mut use := []int{}
	if parts {
		// The parts' union: every part that holds the first segment's name
		// must have promoted the column exactly, and no part may hold the name
		// as a root or deeper than depth 1 (a dead row's part counts too — the
		// union only ever declines more). A part without the name holds no
		// match; with no part holding it, the row scan answers.
		c := ms.col
		mut sums := []ColumnarSummary{cap: c.schemas.len}
		for sch in c.schemas {
			sums << store_columnar_summary_of(sch)
		}
		for p in c.parts {
			sm := sums[p.schema]
			if segs[0] in sm.deep {
				return none
			}
			if segs[0] !in sm.tops {
				continue
			}
			exact := sm.specs[col_name] or { return none }
			if !exact {
				return none
			}
			use << p.n
		}
		if use.len == 0 {
			return none
		}
	} else {
		info := store_columnar_schema_info(ms)
		if segs[0] in info.deep {
			// The first segment's name occurs as a doc root or deeper than
			// depth 1 somewhere in the corpus — a descendant query could match
			// nodes the column does not carry. Row scan answers.
			return none
		}
		mut promoted := false
		mut exact := false
		for s in info.specs {
			if s.name == col_name {
				promoted = true
				exact = s.exact
				break
			}
		}
		if !promoted || !exact {
			return none
		}
	}
	if attr_name != '' {
		// The attribute axis on a promoted column: promotion admits ONLY
		// attr-less scalar leaves (store_columnar_child_shape), so no
		// candidate carries the attribute — provably empty, answered
		// without touching the file.
		return []StoreQueryMatch{}
	}
	if preds.len > 0 {
		// The row-invariant predicate verdict (W4): every candidate the walk
		// yields for this column IS `[leaf <scalar>]` — no attrs, no element
		// children, one per document — so one evaluation decides all rows,
		// for the predicate shapes that read nothing else: attribute tests and
		// compares, positions, and their and / or / not. Anything else (a
		// child path, the leaf's value, a call) is the row scan's
		// (cx-platform-store#38). The verdict is the row scan's own evaluator
		// (store.md §12) over the invariant shape, so parity holds by
		// construction; a verdict that raises is the row scan's to raise.
		for pr in preds {
			pe := pr.expr or { return none }
			if !store_columnar_pred_invariant(pe) {
				return none
			}
		}
		q := store_path_compile(target) or { return none }
		mut shape := cx.mk_element(cx.Element{
			name: leaf_name
		})
		if segs.len == 2 {
			shape = cx.mk_element(cx.Element{
				name:  segs[0]
				items: [shape]
			})
		}
		row := cx.mk_element(cx.Element{
			name:  'cx-columnar-row'
			items: [shape]
		})
		mut env := code.new_sandbox_env()
		vrows, verr := store_path_rows(row, &q, mut env)
		if _ := verr {
			return none
		}
		if vrows.len == 0 {
			return []StoreQueryMatch{}
		}
	}
	if parts {
		return store_columnar_parts_matches(ms, use, col_name, leaf_name)
	}
	// Read the column projection from the durable file/object (the columnar fast
	// path) — only the projected column + __cx_key MATERIALIZE; every other
	// column's payload cursor-skips in the reader (no row materialization on
	// the pushdown path — cxstore_columnar_backend §6).
	framed := store_columnar_read_framed(ms) or { return none }
	doc := cx.parse_data_bin_projected(framed, [col_name, store_columnar_reserved_key]) or {
		return none
	}
	td := store_columnar_table_of(doc) or { return none }
	key_idx, _ := store_columnar_reserved_indices(td) or { return none }
	mut col_idx := -1
	for i, c in td.cols {
		if c.name == col_name {
			col_idx = i
			break
		}
	}
	if col_idx < 0 {
		return none
	}
	mut results := []StoreQueryMatch{}
	for row in td.rows {
		if key_idx >= row.len || col_idx >= row.len {
			continue
		}
		cell := row[col_idx]
		if cell is cx.NullValue {
			continue // field absent in this doc
		}
		key := store_columnar_cell_str(row[key_idx])
		field_el := cx.mk_element(cx.Element{
			name:  leaf_name
			items: [store_columnar_cell_to_node(cell)]
		})
		results << StoreQueryMatch{
			hash: key
			node: field_el
		}
	}
	return results
}

// ── parts under a manifest (cx-platform-store#26 slice 3, store.md §8) ─────

// ColumnarSummary is one part's promoted-column summary, read back from the
// manifest: each promoted column's exactness bit, the top-level names, and the
// names seen as a root or deeper than depth 1.
struct ColumnarSummary {
mut:
	specs map[string]bool
	tops  map[string]bool
	deep  map[string]bool
}

// store_columnar_summary writes a part's schema as its manifest summary
// (ColState.schemas): one line per promoted column, top-level name and deep
// name. Field names hold no space or newline, so a line is its fields.
fn store_columnar_summary(info ColumnarSchemaInfo) string {
	mut sb := strings.new_builder(128)
	for f in info.specs {
		sb.write_string('c ${f.type_name} ${if f.exact { 'e' } else { 'i' }} ${f.name}\n')
	}
	mut tops := info.tops.keys()
	tops.sort()
	for t in tops {
		sb.write_string('t ${t}\n')
	}
	mut deep := info.deep.keys()
	deep.sort()
	for d in deep {
		sb.write_string('d ${d}\n')
	}
	return sb.str()
}

fn store_columnar_summary_of(text string) ColumnarSummary {
	mut sm := ColumnarSummary{}
	for line in text.split('\n') {
		if line.len < 3 || line[1] != ` ` {
			continue
		}
		match line[0] {
			`c` {
				f := line.split_nth(' ', 4)
				if f.len == 4 {
					sm.specs[f[3]] = f[2] == 'e'
				}
			}
			`t` {
				sm.tops[line[2..]] = true
			}
			`d` {
				sm.deep[line[2..]] = true
			}
			else {}
		}
	}
	return sm
}

// store_columnar_promoted_count answers how many distinct columns the table
// promotes: the union of its parts' and its hot docs'.
fn store_columnar_promoted_count(ms &MemStore) int {
	mut names := map[string]bool{}
	if ms.col != unsafe { nil } && !ms.col.legacy {
		for sch in ms.col.schemas {
			for name, _ in store_columnar_summary_of(sch).specs {
				names[name] = true
			}
		}
	}
	for f in store_columnar_schema(ms) {
		names[f.name] = true
	}
	return names.len
}

fn store_columnar_part_path(ms &MemStore, n int) string {
	ext := if ms.encoding == 'arrow-ipc' { 'arrow' } else { 'parquet' }
	return '${store_col_root(ms)}.part-${n}.${ext}'
}

// store_columnar_ptr is a level record's 32-byte root on a columnar table: the
// part number and the row, little-endian u64s, then zeros.
fn store_columnar_ptr(n int, row int) []u8 {
	mut b := []u8{len: 32}
	cold_set_u64(mut b, 0, i64(n))
	cold_set_u64(mut b, 8, i64(row))
	return b
}

// store_columnar_sync hands a seal's part file to the device without draining
// the drive's cache (cxstore.image_sync): nothing names the part until the
// manifest that lists it is renamed into place, and that manifest is the
// seal's last file, flushed `full` — on macOS its F_FULLFSYNC drains every
// file the seal wrote before it (store.md §10.1, "One device flush per
// background job"; cx-platform-store#32: a seal paid one F_FULLFSYNC per
// file, six a seal, at every level including `none`). A seal at `none`
// never calls it (store_columnar_seal_flush).
fn store_columnar_sync(path string) ! {
	mut f := os.open(path)!
	ok := cxstore.image_sync(f.fd)
	f.close()
	if !ok {
		return error('fsync failed')
	}
}

fn store_columnar_digits(s string) bool {
	return s.len > 0 && s.bytes().all(it.is_digit())
}

// store_columnar_file_kind answers what the directory entry `e` is to the
// table whose file name is `base`: 'part' (`<base>.part-<n>.parquet|arrow`),
// 'level' (`<base>.level-<n>`), 'tmp' (a level's or the manifest's temp
// file), or '' — not one of the table's (names are matched whole, so a
// neighbour table's files never are).
fn store_columnar_file_kind(base string, e string) string {
	if !e.starts_with(base + '.') {
		return ''
	}
	rest := e[base.len + 1..]
	if rest.starts_with('part-') {
		tail := rest['part-'.len..]
		dot := tail.index('.') or { return '' }
		ext := tail[dot + 1..]
		if store_columnar_digits(tail[..dot]) && (ext == 'parquet' || ext == 'arrow') {
			return 'part'
		}
	} else if rest.starts_with('level-') {
		tail := rest['level-'.len..]
		dot := tail.index('.') or { -1 }
		if dot < 0 {
			return if store_columnar_digits(tail) { 'level' } else { '' }
		}
		if store_columnar_digits(tail[..dot]) && tail[dot..].starts_with('.tmp.') {
			return 'tmp'
		}
	} else if rest.starts_with('manifest.tmp.') {
		return 'tmp'
	}
	return ''
}

// store_columnar_write_part writes the documents `bodies` under `keys` as one
// part file (fsynced when `flush`) and answers its number and its summary's
// index in `schemas` (appended when new).
fn store_columnar_write_part(mut ms MemStore, mut schemas []string, keys []string, bodies []string, flush bool) !(int, int) {
	mut c := ms.col
	n := c.next
	c.next++
	sid := store_columnar_write_part_n(ms, mut schemas, keys, bodies, n, flush)!
	return n, sid
}

// store_columnar_write_part_n writes part `n` (its number drawn by the
// caller) and answers its schema's index in `schemas`. It reads the store and
// writes only the part's file, so a commit runs it on a worker
// (cx-platform-store#26, store_columnar_write_parts).
fn store_columnar_write_part_n(ms &MemStore, mut schemas []string, keys []string, bodies []string, n int, flush bool) !int {
	mut pb := ColPartBuf{}
	return store_columnar_write_part_buf(ms, mut schemas, keys, bodies, n, flush, mut pb)
}

// store_col_nil_node stands in a held document's element list between parts
// (the batch's trees go)
const store_col_nil_node = cx.mk_string('')

// store_columnar_part_docs fills pb.docs with the part's documents: the node
// lane's trees where the puts kept them (#29), else one parse. A held
// document whose list is its own one node takes the tree in place.
fn store_columnar_part_docs(ms &MemStore, keys []string, bodies []string, mut pb ColPartBuf) {
	for pb.docs.len < bodies.len {
		pb.docs << cx.Document{
			elements: [store_col_nil_node]
		}
	}
	for i, body in bodies {
		if nd := ms.col.nodes[keys[i]] {
			if pb.docs[i].elements.len == 1 && pb.docs[i].prolog.len == 0 {
				pb.docs[i].elements[0] = nd
			} else {
				pb.docs[i] = cx.Document{
					elements: [nd]
				}
			}
		} else {
			pb.docs[i] = cx.parse(body) or { cx.Document{} }
		}
	}
}

// store_columnar_part_docs_let_go drops the trees and texts pb names (its
// lists stay)
fn store_columnar_part_docs_let_go(mut pb ColPartBuf) {
	for i in 0 .. pb.docs.len {
		if pb.docs[i].elements.len == 1 && pb.docs[i].prolog.len == 0 {
			pb.docs[i].elements[0] = store_col_nil_node
			pb.docs[i].doctype = none
		} else {
			pb.docs[i] = cx.Document{
				elements: [store_col_nil_node]
			}
		}
	}
	for i in 0 .. pb.bodies.len {
		pb.bodies[i] = ''
	}
	pb.bodies.clear()
}

// store_columnar_write_part_buf is store_columnar_write_part_n with the
// part's documents built in `pb`
fn store_columnar_write_part_buf(ms &MemStore, mut schemas []string, keys []string, bodies []string, n int, flush bool, mut pb ColPartBuf) !int {
	store_columnar_part_docs(ms, keys, bodies, mut pb)
	defer {
		store_columnar_part_docs_let_go(mut pb)
	}
	docs := pb.docs[..bodies.len]
	info := store_columnar_schema_info_docs(docs)
	mut t := store_columnar_columns(keys, bodies, docs, info.specs) or {
		return error('columnar ${ms.url}: frame build failed: ${err.msg()}')
	}
	path := store_columnar_part_path(ms, n)
	store_columnar_write_columns(mut t, path, ms.encoding) or {
		os.rm(path) or {}
		return error('columnar ${ms.url}: part write failed: ${err.msg()}')
	}
	if flush {
		store_columnar_sync(path) or {
			os.rm(path) or {}
			return error('columnar ${ms.url}: part sync failed: ${err.msg()}')
		}
	}
	sum := store_columnar_summary(info)
	mut sid := schemas.index(sum)
	if sid < 0 {
		sid = schemas.len
		schemas << sum
	}
	return sid
}

// store_columnar_level_write lands one level image under a fresh number
// (fsynced plain when `flush`, atomic rename: the seal's manifest, flushed
// after it, is what names it — store_columnar_sync) and answers its file name
// and CRC.
fn store_columnar_level_write(mut ms MemStore, img []u8, flush bool) !(string, string) {
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	mut c := ms.col
	name := '${os.base(store_col_root(ms))}.level-${c.next}'
	c.next++
	path := os.join_path(os.dir(store_col_root(ms)), name)
	tmp := path + '.tmp.${os.getpid()}'
	store_write_bytes_image(tmp, img, flush) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: level write failed: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: level rename failed: ${err.msg()}')
	}
	return name, sum
}

// store_columnar_level_merge writes the merge of the stack's two top levels
// to the next level file the way store_columnar_level_write writes an image
// (temp, synced when `flush`, renamed), streamed through a ColdSpill
// (cx-platform-store#26, as #17's background merge): the commit holds a chunk
// of the merged image, not the whole of it, so a merge's garbage on the
// collector's heap no longer grows with the size of the levels it joins.
fn store_columnar_level_merge(mut ms MemStore, levels []&ColdRefs, names []string, sums []string, k int, flush bool) !(string, string) {
	mut c := ms.col
	name := '${os.base(store_col_root(ms))}.level-${c.next}'
	c.next++
	path := os.join_path(os.dir(store_col_root(ms)), name)
	tmp := path + '.tmp.${os.getpid()}'
	mut sp := cold_spill_open(tmp, cold_merge_spill_chunk) or {
		return error('columnar ${ms.url}: level write failed: ${err.msg()}')
	}
	st := cold_stack_of(levels, names, sums)
	if k > 2 {
		// cx-platform-store#99 P3c: the table's merge scratch when no job holds it
		if c.merge_scr == unsafe { nil } {
			c.merge_scr = &ColdMergeScratch{}
		}
		mut scr := if c.merge == unsafe { nil } { c.merge_scr } else { &ColdMergeScratch{} }
		cold_merge_group_to_s(st, levels.len - k, mut sp, mut scr) or {
			sp.abort()
			os.rm(tmp) or {}
			return error('columnar ${ms.url}: level merge failed: ${err.msg()}')
		}
	} else {
		cold_merge_top_to(st, mut sp) or {
			sp.abort()
			os.rm(tmp) or {}
			return error('columnar ${ms.url}: level merge failed: ${err.msg()}')
		}
	}
	sp.land_at(flush) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: level write failed: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: level rename failed: ${err.msg()}')
	}
	return name, sp.sum
}

// store_columnar_manifest_text renders a manifest: the magic, the encoding,
// the next file number, the summaries, the parts in order, the levels bottom
// first, and a CRC-32 of everything before it.
fn store_columnar_manifest_text(ms &MemStore, parts []ColPart, schemas []string, names []string, sums []string) string {
	mut sb := strings.new_builder(256)
	sb.write_string('${store_columnar_manifest_magic}\n')
	sb.write_string('E\t${ms.encoding}\n')
	sb.write_string('N\t${ms.col.next}\n')
	for sch in schemas {
		sb.write_string('S\t${sch.len}\n')
		sb.write_string(sch)
		sb.write_string('\n')
	}
	for p in parts {
		sb.write_string('P\t${p.n}\t${p.rows}\t${p.schema}\n')
	}
	for i, nm in names {
		sb.write_string('L\t${sums[i]}\t${nm}\n')
	}
	body := sb.str()
	return body + 'Z\t${cxstore.crc32_ieee(body.bytes()):08x}\n'
}

// store_columnar_manifest_write replaces the manifest: a temp file in the same
// directory, flushed `full` when `flush` (else written only: a seal at `none`,
// store.md §10.1), then renamed — the commit point.
fn store_columnar_manifest_write(ms &MemStore, text string, flush bool) ! {
	man := store_col_root(ms) + store_columnar_manifest_suffix
	tmp := man + '.tmp.${os.getpid()}'
	store_write_file_at(tmp, text, if flush { cxstore.Durability.full } else { .nosync }) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: manifest write failed: ${err.msg()}')
	}
	os.mv(tmp, man) or {
		os.rm(tmp) or {}
		return error('columnar ${ms.url}: manifest rename failed: ${err.msg()}')
	}
}

// store_columnar_manifest_load reads the manifest (its CRC checked, its
// encoding the one the open states), maps its levels as the cold tier, checks
// every part file it names is present, and takes the erasure records from the
// top level.
fn store_columnar_manifest_load(mut ms MemStore) ! {
	man := store_col_root(ms) + store_columnar_manifest_suffix
	text := os.read_file(man) or { return error('manifest ${man} unreadable: ${err.msg()}') }
	zi := text.last_index('\nZ\t') or { return error('manifest ${man} has no CRC record') }
	body := text[..zi + 1]
	if text[zi + 3..].trim_right('\n') != '${cxstore.crc32_ieee(body.bytes()):08x}' {
		return error('manifest ${man} fails its CRC')
	}
	mut c := ms.col
	mut parts := []ColPart{}
	mut schemas := []string{}
	mut names := []string{}
	mut sums := []string{}
	mut next := 0
	mut i := 0
	mut first := true
	base := os.base(store_col_root(ms))
	for i < body.len {
		nl := body.index_after('\n', i) or { -1 }
		if nl < 0 {
			return error('manifest ${man} is malformed (torn line)')
		}
		line := body[i..nl]
		i = nl + 1
		if first {
			if line != store_columnar_manifest_magic {
				return error('manifest ${man} has a bad magic')
			}
			first = false
			continue
		}
		f := line.split('\t')
		match f[0] {
			'E' {
				if f.len != 2 || f[1] != ms.encoding {
					return error('manifest ${man} records encoding ${f[1..].join(' ')}, opened as ${ms.encoding}')
				}
			}
			'N' {
				if f.len != 2 || !store_columnar_digits(f[1]) {
					return error('manifest ${man} is malformed (N)')
				}
				next = f[1].int()
			}
			'S' {
				if f.len != 2 || !store_columnar_digits(f[1]) || i + f[1].int() + 1 > body.len
					|| body[i + f[1].int()] != `\n` {
					return error('manifest ${man} is malformed (S)')
				}
				schemas << body[i..i + f[1].int()]
				i += f[1].int() + 1
			}
			'P' {
				if f.len != 4 || !store_columnar_digits(f[1]) || !store_columnar_digits(f[2])
					|| !store_columnar_digits(f[3]) || f[3].int() >= schemas.len {
					return error('manifest ${man} is malformed (P)')
				}
				parts << ColPart{
					n:      f[1].int()
					rows:   f[2].int()
					schema: f[3].int()
				}
			}
			'L' {
				if f.len != 3 || store_columnar_file_kind(base, f[2]) != 'level' {
					return error('manifest ${man} is malformed (L)')
				}
				sums << f[1]
				names << f[2]
			}
			else {
				return error('manifest ${man} is malformed (record ${f[0]})')
			}
		}
	}
	for p in parts {
		if p.n >= next || !os.exists(store_columnar_part_path(ms, p.n)) {
			return error('manifest ${man} names part ${p.n}, which is missing')
		}
	}
	mut levels := []&ColdRefs{}
	for k, nm in names {
		l := cold_refs_open(os.join_path(os.dir(store_col_root(ms)), nm), sums[k]) or {
			for mut o in levels {
				o.close()
			}
			return error('manifest ${man}: level ${nm}: ${err.msg()}')
		}
		levels << l
	}
	c.parts = parts
	c.schemas = schemas
	c.next = next
	if levels.len > 0 {
		st := cold_stack_of(levels, names, sums)
		store_sfilt_adopt(mut ms, st)
		ms.cold = st
		ms.refs_crc = st.top_sum()
		for e in st.erased()! {
			store_replay_apply_erased(mut ms, e[0], e[1])
		}
	}
}

// store_columnar_release_cold unmaps the levels of a table whose open failed.
fn store_columnar_release_cold(mut ms MemStore) {
	if ms.cold != unsafe { nil } {
		mut st := ms.cold
		st.close()
		ms.cold = unsafe { nil }
	}
}

// store_columnar_sweep (a writable open) removes the part, level and temp
// files the manifest does not name — what a crash before a manifest rename
// left — and a single-file table a crash left beside the manifest that
// converted it.
fn store_columnar_sweep(ms &MemStore) {
	dir := os.dir(store_col_root(ms))
	base := os.base(store_col_root(ms))
	mut keep := map[string]bool{}
	for p in ms.col.parts {
		keep[os.base(store_columnar_part_path(ms, p.n))] = true
	}
	if ms.cold != unsafe { nil } {
		for nm in ms.cold.names {
			keep[nm] = true
		}
	}
	for e in os.ls(dir) or { []string{} } {
		if store_columnar_file_kind(base, e) != '' && e !in keep {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
	if !ms.col.legacy && os.exists(store_col_root(ms) + store_columnar_manifest_suffix) {
		os.rm(store_col_root(ms)) or {}
		os.rm(store_col_root(ms) + store_columnar_alias_suffix) or {}
	}
}

// store_columnar_commit commits the hot tier of a local table (store.md §8):
// its documents as part files of at most store_columnar_part_rows rows, a key
// index level holding their keys → part rows, the aliases set and the keys
// and aliases removed since the last commit, and the erasure records; the
// levels merge while the lower is no more than twice the upper (under the
// cold cap); then the manifest is renamed — the commit point. A failure
// before the rename removes what it wrote and leaves the store as it was
// (the delta log still holds every record). After it the hot tier is empty,
// the delta log and a converted single-file table go, and the lineage seals
// at the new levels.
fn store_columnar_commit(mut ms MemStore) ! {
	if ms.read_only || ms.col == unsafe { nil } {
		return
	}
	c := ms.col
	if !c.legacy && ms.columnar_delta_recs == 0 && ms.doc_order.len == 0
		&& ms.aliases.len == 0 && ms.cold_dead.len == 0 && ms.cold_alias_dead.len == 0 {
		return
	}
	flush := store_columnar_seal_flush(mut ms)
	// cx-platform-store#26: the lineage seal's segment work reads and writes
	// only the lineage (store_lineage_seal_prep), so it runs on a worker
	// beside the part and refs work below; the seal's commit point, the
	// sidecar that names the refs stack, follows the manifest as before
	if !(ms.lineage_active && ms.lineage_path != '' && !store_lineage_is_bucket(ms)) {
		store_columnar_commit_body(mut ms, flush)!
		return
	}
	// a put-docs commit leaves a lineage merge that is due to a job on a
	// worker (store_lineage_merge_bg.v), as its refs levels' (commit_body)
	th := spawn store_lineage_seal_prep_on(ms, flush, ms.batch_frame && store_columnar_is_local(ms))
	store_columnar_commit_body(mut ms, flush) or {
		store_lineage_seal_drop(mut ms, th.wait())
		return err
	}
	p := th.wait()
	if p.ok {
		lph := store_put_alloc_to(mut ms, put_alloc_lineage)
		store_lineage_seal_publish(mut ms, p, ms.refs_crc, flush)
		store_put_alloc_back(mut ms, lph)
	}
}

// store_lineage_seal_prep_on — store_lineage_seal_prep for a worker: the
// caller holds the op lock and does not touch the lineage until it joins
fn store_lineage_seal_prep_on(msp &MemStore, flush bool, bg bool) LinSealPrep {
	mut ms := unsafe { msp }
	// cx-platform-store#99: a worker's bytes are the lineage's
	m0 := gc_thread_allocated()
	p := store_lineage_seal_prep_bg(mut ms, flush, bg)
	store_put_alloc_add(put_alloc_lineage, gc_thread_allocated() - m0)
	return p
}

// store_columnar_write_parts_w — store_columnar_write_parts on a worker; its
// bytes are the commit's (cx-platform-store#99)
fn store_columnar_write_parts_w(ms &MemStore, ranges [][]int, base int, schemas_in []string, flush bool) ColPartsOut {
	m0 := gc_thread_allocated()
	o := store_columnar_write_parts(ms, ranges, base, schemas_in, flush)
	store_put_alloc_add(put_alloc_commit, gc_thread_allocated() - m0)
	return o
}

// store_columnar_commit_body — a commit's parts, refs level and manifest
// (the lineage seal is the caller's)
// store_columnar_write_parts writes the commit's parts (rows `ranges` of the
// hot order, part numbers base, base+1, …) — on a worker beside the refs
// level (cx-platform-store#26): it reads the hot rows and writes only the
// parts' files; the caller does not touch the rows until it joins
fn store_columnar_write_parts(ms &MemStore, ranges [][]int, base int, schemas_in []string, flush bool) ColPartsOut {
	mut schemas := schemas_in.clone()
	mut parts := []ColPart{cap: ranges.len}
	mut fresh := []string{cap: ranges.len}
	// cx-platform-store#99: the part's lists are the commit state's (one
	// writer at a time: the commit joins or drops a batch's before it starts
	// its own)
	mut pb := unsafe { ms.col.pbuf }
	if pb == unsafe { nil } {
		pb = &ColPartBuf{}
	}
	for ri, rg in ranges {
		n := base + ri
		keys := ms.doc_order[rg[0]..rg[1]]
		pb.bodies.clear()
		for k in keys {
			pb.bodies << ms.docs[k] or { '' }
		}
		bodies := pb.bodies
		sid := store_columnar_write_part_buf(ms, mut schemas, keys, bodies, n, flush, mut pb) or {
			return ColPartsOut{
				fail:  err.msg()
				fresh: fresh
			}
		}
		fresh << store_columnar_part_path(ms, n)
		parts << ColPart{
			n:      n
			rows:   keys.len
			schema: sid
		}
	}
	return ColPartsOut{
		parts:   parts
		schemas: schemas
		fresh:   fresh
	}
}

// store_columnar_part_ranges — the hot order's rows as part ranges of at most
// store_columnar_part_rows rows
fn store_columnar_part_ranges(n int) [][]int {
	mut ranges := [][]int{}
	mut at := 0
	for at < n {
		end := if at + store_columnar_part_rows < n { at + store_columnar_part_rows } else { n }
		ranges << [at, end]
		at = end
	}
	return ranges
}

// ── a put-docs batch's parts, written while its aliases stage ─────────────
// cx-platform-store#26. A commit's parts were written from its start, beside
// its refs level, and the caller waited for them once its own work was done
// (ColPartsOut wait 336 of put-docs' 4,194 calling-thread samples, w26 2M on
// box-2, store 691c668: the part writer is the commit's longest leg). A part
// holds the hot documents and nothing else, and a put-docs batch has staged
// every one of them before it stages its first alias: the batch starts the
// writer there (store_columnar_parts_early), on the part numbers the commit
// will draw, and the commit takes its parts when the hot order and the file
// counter are as the writer read them (store_columnar_commit_body), flushing
// the files itself where its seal flushes. A batch that is refused, or whose
// release fails before the commit, joins the writer and removes its files
// (store_columnar_parts_early_drop) before it puts the hot tier back.

// store_columnar_parts_early starts the writer of the hot documents' parts.
// Caller holds the op lock and does not touch the hot documents, their order
// or the file counter until the commit or the drop.
fn store_columnar_parts_early(mut ms MemStore) {
	if ms.col == unsafe { nil } || ms.read_only {
		return
	}
	mut c := ms.col
	if c.early_off || c.legacy || c.early_th.len > 0 || ms.doc_order.len == 0 {
		return
	}
	c.early_base = c.next
	c.early_rows = ms.doc_order.len
	c.early_started++
	c.early_th << spawn store_columnar_write_parts_w(ms, store_columnar_part_ranges(ms.doc_order.len),
		c.next, c.schemas, false)
}

// store_columnar_parts_early_drop joins a writer no commit took and removes
// the files it wrote (none: nothing)
fn store_columnar_parts_early_drop(mut ms MemStore) {
	if ms.col == unsafe { nil } || ms.col.early_th.len == 0 {
		return
	}
	mut c := ms.col
	o := c.early_th[0].wait()
	c.early_th.clear()
	store_columnar_rm_all(o.fresh)
}

fn store_columnar_commit_body(mut ms MemStore, flush bool) ! {
	mut c := ms.col
	mut fresh := []string{}
	mut parts := c.parts.clone()
	mut schemas := c.schemas.clone()
	// cx-platform-store#26: the parts' numbers are drawn first (the levels
	// draw from the same counter), so the refs level that points at them is
	// built and written here while a worker writes the parts themselves; both
	// are on disk before the manifest names them, as before
	ranges := store_columnar_part_ranges(ms.doc_order.len)
	base := c.next
	c.next += ranges.len
	// cx-platform-store#99: the level's records, their 32-byte roots and the
	// encode's working memory are the commit state's, reused from commit to
	// commit (a root was its own allocation, the lists and the image new each
	// commit); a root is a slice of one block
	mut docs := unsafe { c.cdocs }
	docs.clear()
	mut roots := unsafe { c.roots }
	if roots.len < 32 * ms.doc_order.len {
		roots = []u8{len: 32 * ms.doc_order.len}
	}
	mut at := 0
	for ri, rg in ranges {
		for r, k in ms.doc_order[rg[0]..rg[1]] {
			cold_set_u64(mut roots, at, i64(base + ri))
			cold_set_u64(mut roots, at + 8, i64(r))
			docs << ColdDoc{
				key:  k
				root: roots[at..at + 32]
				blob: k in ms.blob_kind
			}
			at += 32
		}
	}
	c.roots = roots
	mut pth := []thread ColPartsOut{}
	// the batch's own writer, started while its aliases staged, when it wrote
	// these rows under these numbers; its files are not flushed yet
	mut early := false
	if c.early_th.len > 0 && ranges.len > 0 && c.early_base == base
		&& c.early_rows == ms.doc_order.len {
		pth << c.early_th[0]
		c.early_th.clear()
		c.early_used++
		early = true
	} else {
		store_columnar_parts_early_drop(mut ms)
		if ranges.len > 0 {
			pth << spawn store_columnar_write_parts_w(ms, ranges, base, schemas, flush)
		}
	}
	mut pout := ColPartsOut{
		schemas: schemas
	}
	defer {
		// a return before the join below still waits for the worker, and
		// removes its parts (an error return; nothing names them)
		if pth.len > 0 {
			o := pth[0].wait()
			store_columnar_rm_all(o.fresh)
		}
	}
	mut als := unsafe { c.cals }
	als.clear()
	for name in ms.alias_order {
		als << ColdAlias{
			name:  name
			value: ms.aliases[name] or { '' }
		}
	}
	if ms.aliases.len > ms.alias_order.len {
		// a hot alias outside alias_order overrides a cold one in place
		mut ordered := map[string]bool{}
		for name in ms.alias_order {
			ordered[name] = true
		}
		for name, v in ms.aliases {
			if name !in ordered {
				als << ColdAlias{
					name:  name
					value: v
					over:  true
				}
			}
		}
	}
	mut erased := [][]string{cap: ms.erased_order.len}
	for h in ms.erased_order {
		erased << [h, ms.erased[h] or { '' }]
	}
	cold_refs_encode_level_into(mut c.enc, docs, als, erased, ms.cold_dead.keys(), ms.cold_alias_dead.keys(),
		store_root_count(ms), store_alias_count(ms))
	img := c.enc.b
	// the lists stay with the commit state; the keys they named go
	for i in 0 .. docs.len {
		docs[i] = ColdDoc{}
	}
	for i in 0 .. als.len {
		als[i] = ColdAlias{}
	}
	c.cdocs = docs
	c.cals = als
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	if ms.cold != unsafe { nil } {
		levels = ms.cold.levels.clone()
		names = ms.cold.names.clone()
		sums = ms.cold.sums.clone()
	}
	// cx-platform-store#26: a put-docs commit leaves its merges to a job on a
	// worker (store_columnar_merge_bg.v) and takes a finished one here; any
	// other commit waits for a job in flight and merges as before
	bg := ms.batch_frame && store_columnar_is_local(ms)
	mph := store_put_alloc_to(mut ms, put_alloc_merge)
	store_columnar_merge_take(mut ms, mut levels, mut names, mut sums, mut fresh, !bg)
	store_put_alloc_back(mut ms, mph)
	store_columnar_stack_push(mut ms, mut levels, mut names, mut sums, mut fresh, img, flush,
		bg) or {
		store_columnar_close_new(levels, ms.cold)
		store_columnar_rm_all(fresh)
		return err
	}
	if pth.len > 0 {
		pout = pth[0].wait()
		pth.clear()
		if pout.fail != '' {
			store_columnar_close_new(levels, ms.cold)
			store_columnar_rm_all(fresh)
			store_columnar_rm_all(pout.fresh)
			return error(pout.fail)
		}
		if early && flush {
			for pf in pout.fresh {
				store_columnar_sync(pf) or {
					store_columnar_close_new(levels, ms.cold)
					store_columnar_rm_all(fresh)
					store_columnar_rm_all(pout.fresh)
					return error('columnar ${ms.url}: part sync failed: ${err.msg()}')
				}
			}
		}
		mut all := pout.fresh.clone()
		all << fresh
		fresh = all.clone()
		parts << pout.parts
		schemas = pout.schemas.clone()
	}
	man_text := store_columnar_manifest_text(ms, parts, schemas, names, sums)
	// the batch's lineage records are in the sidecar before the manifest
	// names the state they record (store_lineage_drain_spawn)
	store_lineage_drain_join(mut ms)
	before := store_columnar_s3_named_now(ms)
	store_columnar_s3_publish(mut ms, fresh, names, man_text) or {
		store_columnar_close_new(levels, ms.cold)
		store_columnar_rm_all(fresh)
		return err
	}
	store_columnar_manifest_write(ms, man_text, flush) or {
		store_columnar_close_new(levels, ms.cold)
		store_columnar_rm_all(fresh)
		return err
	}
	converted := c.legacy
	// committed: the levels just named ARE the committed rows now
	c.parts = parts
	c.schemas = schemas
	store_columnar_adopt(mut ms, levels, names, sums, fresh)
	if bg {
		store_columnar_merge_spawn(mut ms, flush)
	}
	os.rm(store_col_root(ms) + store_columnar_delta_suffix) or {}
	// cx-platform-store#31: the held delta log went with the file; the next
	// put starts a new one
	ms.rec_log.close()
	if c.legacy {
		os.rm(store_col_root(ms)) or {}
		os.rm(store_col_root(ms) + store_columnar_alias_suffix) or {}
		c.legacy = false
	}
	ms.columnar_delta_recs = 0
	ms.columnar_pushdown = store_columnar_promoted_count(ms) > 0
	store_columnar_s3_retire(mut ms, before, converted)
}

// store_columnar_seal_flush answers whether a commit's seal flushes its files
// (store.md §10.1, cx-platform-store#47): a seal is flushed per its table's
// durability — at `full` and `barrier` as the one-flush-per-job rule says, at
// `none` not at all — or at the stronger level the commit it lands asked for
// (a batch's own `durability`, or a delta-log record flushed stronger), so a
// receipt still means what its level says.
fn store_columnar_seal_flush(mut ms MemStore) bool {
	mut lvl := cxstore.durability_strongest(ms.durability, if ms.level_pinned {
		ms.pinned_level
	} else {
		store_take_flush_level(mut ms)
	})
	if ms.columnar_delta_recs > 0 {
		lvl = cxstore.durability_strongest(lvl, ms.columnar_delta_level)
	}
	return lvl != .nosync
}

fn store_columnar_rm_all(paths []string) {
	for p in paths {
		os.rm(p) or {}
	}
}

// store_columnar_close_new unmaps the levels of `levels` the current stack
// does not hold (a failed commit's or gc's own).
fn store_columnar_close_new(levels []&ColdRefs, cur &ColdStack) {
	for l in levels {
		if cur == unsafe { nil } || !cold_holds(cur.levels, l) {
			mut m := l
			m.close()
		}
	}
}

// store_columnar_stack_push lands the level image `img` on top of the stack
// (levels/names/sums) and merges the top levels in groups
// (store_columnar_merge_group, cx-platform-store#26): five levels of a size
// under the cold cap merge in one pass, each record copied once, so a record
// is copied about three times on its way to the cap where pairwise merges
// copied it once per doubling, and a lookup still reads O(log) levels below
// the cap. A group holding a level written before CXREFS05 merges as a pair.
// Every file it writes joins `fresh`.
fn store_columnar_stack_push(mut ms MemStore, mut levels []&ColdRefs, mut names []string, mut sums []string, mut fresh []string, img []u8, flush bool, bg bool) ! {
	dir := os.dir(store_col_root(ms))
	name, sum := store_columnar_level_write(mut ms, img, flush)!
	fresh << os.join_path(dir, name)
	levels << cold_refs_open(os.join_path(dir, name), sum) or {
		return error('columnar ${ms.url}: level reopen failed: ${err.msg()}')
	}
	names << name
	sums << sum
	cap := store_cold_cap(ms)
	for {
		// cx-platform-store#26: a put-docs commit merges nothing itself — a
		// job in flight holds the stack's top levels, and a group of CXREFS05
		// levels is the next job's (store_columnar_merge_spawn)
		if bg && ms.col.merge != unsafe { nil } {
			break
		}
		mut k := store_columnar_merge_group(levels.map(it.size()), cap)
		if bg && store_columnar_merge_bg_due(ms, levels, k) {
			break
		}
		if k < 2 {
			// an older stack: the pair policy for a pair holding a level
			// written before CXREFS05
			n := levels.len
			if n >= 2 && (!levels[n - 2].v5 || !levels[n - 1].v5)
				&& levels[n - 2].size() <= 2 * levels[n - 1].size()
				&& levels[n - 2].size() + levels[n - 1].size() <= cap {
				k = 2
			} else {
				break
			}
		}
		for x in levels.len - k .. levels.len {
			if !levels[x].v5 {
				k = 2
			}
		}
		mph := store_put_alloc_to(mut ms, put_alloc_merge)
		mname, msum := store_columnar_level_merge(mut ms, levels, names, sums, k, flush) or {
			store_put_alloc_back(mut ms, mph)
			return err
		}
		store_put_alloc_back(mut ms, mph)
		fresh << os.join_path(dir, mname)
		merged := cold_refs_open(os.join_path(dir, mname), msum) or {
			return error('columnar ${ms.url}: level reopen failed: ${err.msg()}')
		}
		// the merged pair stays mapped by the current stack until the adopt;
		// a level this commit wrote is its own to close
		for l in levels[levels.len - k..] {
			if ms.cold == unsafe { nil } || !cold_holds(ms.cold.levels, l) {
				mut m := l
				m.close()
			}
		}
		levels = levels[..levels.len - k].clone()
		names = names[..names.len - k].clone()
		sums = sums[..sums.len - k].clone()
		levels << merged
		names << mname
		sums << msum
	}
}

// store_columnar_adopt installs the levels a manifest just named as the cold
// tier: the hot tier restarts empty, the previous stack's levels the new one
// does not hold are unmapped, and their files (and stale temp files) go.
fn store_columnar_adopt(mut ms MemStore, levels []&ColdRefs, names []string, sums []string, wrote []string) {
	// cx-platform-store#26: the level files this adopt stops naming, by name —
	// the levels of the stack it replaces and the files the commit wrote
	// (`wrote`: paths; a merge's inputs among them)
	mut unnamed := []string{}
	if ms.cold != unsafe { nil } {
		for n in ms.cold.names {
			if n !in names {
				unnamed << n
			}
		}
	}
	for w in wrote {
		n := os.base(w)
		if n !in names && n !in unnamed {
			unnamed << n
		}
	}
	st := cold_stack_of(levels, names, sums)
	store_refs_adopt_cold(mut ms, st)
	ms.docs = map[string]string{}
	// the hot tier's flush bookkeeping (#603, cx-platform-store#20, #21) is
	// the object-graph flush's; a columnar commit has just made every hot
	// record durable, so it restarts empty with the hot tier — kept, it held
	// every alias name the table ever set (cx-platform-store#26: 32 bytes a
	// row, store.md §8 Reads: no alias of the committed rows is held)
	ms.alias_dirty = []
	ms.doc_over_dirty = []
	ms.doc_removed = []
	ms.alias_removed = []
	ms.doc_scanned = 0
	ms.alias_scanned = 0
	ms.has_removals = false
	mut cs := ms.col
	cs.nodes = map[string]cx.Node{}
	ms.refs_crc = st.top_sum()
	dir := os.dir(store_col_root(ms))
	base := os.base(store_col_root(ms))
	// the directory is listed at the first adopt after an open (what a kill
	// left; stale temp files); after it the files go by name — the listing
	// grew with the part count and was the committing thread's at every commit
	mut cand := unnamed.clone()
	if !ms.col_listed {
		ms.col_listed = true
		ms.col_lists++
		cand = os.ls(dir) or { []string{} }
	}
	for e in cand {
		k := store_columnar_file_kind(base, e)
		if (k == 'level' || k == 'tmp') && e !in names && !store_columnar_merge_owns(ms, e) {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
}

// store_columnar_part_load decodes part `n`'s key and document columns into
// the table's one-part cache (a no-op when it is the cached part).
fn store_columnar_part_load(mut ms MemStore, n int) ! {
	mut c := ms.col
	if c.cache_n == n {
		return
	}
	path := store_columnar_part_path(ms, n)
	framed := store_columnar_read_file(path, ms.encoding) or {
		return error('E_STORE_INTEGRITY_MISMATCH: part ${os.base(path)} unreadable: ${err.msg()}')
	}
	doc := cx.parse_data_bin_projected(framed, [store_columnar_reserved_key,
		store_columnar_reserved_doc]) or {
		return error('E_STORE_INTEGRITY_MISMATCH: part ${os.base(path)} undecodable: ${err.msg()}')
	}
	td := store_columnar_table_of(doc) or {
		return error('E_STORE_INTEGRITY_MISMATCH: part ${os.base(path)} has no table payload')
	}
	ki, di := store_columnar_reserved_indices(td) or {
		return error('E_STORE_INTEGRITY_MISMATCH: part ${os.base(path)} lacks the reserved columns')
	}
	mut keys := []string{cap: td.rows.len}
	mut docs := []string{cap: td.rows.len}
	for row in td.rows {
		if ki >= row.len || di >= row.len {
			return error('E_STORE_INTEGRITY_MISMATCH: part ${os.base(path)} has a short row')
		}
		keys << store_columnar_cell_str(row[ki])
		docs << store_columnar_cell_str(row[di])
	}
	c.cache_n = n
	c.cache_keys = keys
	c.cache_docs = docs
}

// store_columnar_row_text reads the document a level record points at (its
// 32-byte `root`: part and row) and checks it: the row holds `key`, and the
// text re-hashes to it — by the raw-bytes rule for a blob, the canonical
// rule otherwise (store.md §8: every read re-hashes; CXER1120 on a mismatch).
fn store_columnar_row_text(mut ms MemStore, key string, root []u8, blob bool) !string {
	n := int(cold_u64(root, 0))
	row := int(cold_u64(root, 8))
	store_columnar_part_load(mut ms, n)!
	c := ms.col
	if row < 0 || row >= c.cache_keys.len || c.cache_keys[row] != key {
		return error('E_STORE_INTEGRITY_MISMATCH: part ${n} row ${row} does not hold ${key}')
	}
	body := c.cache_docs[row]
	rehash := if blob {
		cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(body.bytes()).hex())
	} else {
		cx.cx_text_hash(body) or {
			return error('E_STORE_INTEGRITY_MISMATCH: ${key}: ${err.msg()}')
		}
	}
	if rehash != key {
		return error('E_STORE_INTEGRITY_MISMATCH: stored ${key} rehashes to ${rehash}')
	}
	return body
}

// store_columnar_cold_text reads a committed document (the levels, newest
// first, then its part row). Caller holds the op lock and has checked the key
// is not removed since the last commit.
fn store_columnar_cold_text(mut ms MemStore, key string) !string {
	i, rec := ms.cold.doc_lookup(key, ms.cold.levels.len)
	if i < 0 {
		return error('E_STORE_NOT_FOUND: ${key}')
	}
	l := ms.cold.levels[i]
	return store_columnar_row_text(mut ms, key, l.doc_root_at(rec), l.doc_blob_at(rec))
}

// store_columnar_parts_matches is the pushdown's scan of a table with parts:
// part by part (store order), only `col` and __cx_key materialize, and a row
// answers only while it is its key's live row (the levels' lookup points at
// it — not removed, not re-added later).
fn store_columnar_parts_matches(ms &MemStore, use []int, col string, leaf string) ?[]StoreQueryMatch {
	mut results := []StoreQueryMatch{}
	for n in use {
		framed := store_columnar_read_file(store_columnar_part_path(ms, n), ms.encoding) or {
			return none
		}
		doc := cx.parse_data_bin_projected(framed, [col, store_columnar_reserved_key]) or {
			return none
		}
		td := store_columnar_table_of(doc) or { return none }
		key_idx, _ := store_columnar_reserved_indices(td) or { return none }
		mut col_idx := -1
		for i, cl in td.cols {
			if cl.name == col {
				col_idx = i
				break
			}
		}
		if col_idx < 0 {
			return none
		}
		for r, row in td.rows {
			if key_idx >= row.len || col_idx >= row.len {
				continue
			}
			cell := row[col_idx]
			if cell is cx.NullValue {
				continue
			}
			key := store_columnar_cell_str(row[key_idx])
			li, rec := ms.cold.doc_lookup(key, ms.cold.levels.len)
			if li < 0 {
				continue
			}
			root := ms.cold.levels[li].doc_root_at(rec)
			if cold_u64(root, 0) != i64(n) || cold_u64(root, 8) != i64(r) {
				continue // superseded by a later part's row
			}
			results << StoreQueryMatch{
				hash: key
				node: cx.mk_element(cx.Element{
					name:  leaf
					items: [store_columnar_cell_to_node(cell)]
				})
			}
		}
	}
	return results
}

// ColRewrite is gc's output in progress (store_columnar_gc): the parts and
// levels written so far, and the rows and aliases of the level being filled.
struct ColRewrite {
mut:
	parts   []ColPart
	schemas []string
	levels  []&ColdRefs
	names   []string
	sums    []string
	fresh   []string
	keys    []string
	bodies  []string
	blobs   []bool
	als     []ColdAlias
	live_d  int
	live_a  int
	erased  [][]string
}

// flush writes the rows held as a part and, with the aliases held, a level
// (nothing when both are empty, unless `force`).
fn (mut w ColRewrite) flush(mut ms MemStore, force bool) ! {
	if w.keys.len == 0 && w.als.len == 0 && !force {
		return
	}
	mut docs := []ColdDoc{cap: w.keys.len}
	if w.keys.len > 0 {
		n, sid := store_columnar_write_part(mut ms, mut w.schemas, w.keys, w.bodies, true)!
		w.fresh << store_columnar_part_path(ms, n)
		w.parts << ColPart{
			n:      n
			rows:   w.keys.len
			schema: sid
		}
		for r, k in w.keys {
			docs << ColdDoc{
				key:  k
				root: store_columnar_ptr(n, r)
				blob: w.blobs[r]
			}
		}
	}
	w.live_d += w.keys.len
	w.live_a += w.als.len
	img := cold_refs_encode_level(docs, w.als, w.erased, []string{}, []string{}, w.live_d,
		w.live_a)
	name, sum := store_columnar_level_write(mut ms, img, true)!
	path := os.join_path(os.dir(store_col_root(ms)), name)
	w.fresh << path
	w.levels << cold_refs_open(path, sum)!
	w.names << name
	w.sums << sum
	w.keys = []string{}
	w.bodies = []string{}
	w.blobs = []bool{}
	w.als = []ColdAlias{}
}

fn (mut w ColRewrite) abandon() {
	for mut l in w.levels {
		l.close()
	}
	store_columnar_rm_all(w.fresh)
}

// store_columnar_gc rewrites a local table's live rows into parts of at most
// store_columnar_part_rows rows (store.md §8): the records since the last
// commit are committed first, then the levels are walked in store order — a
// document only where its level is its home, an alias likewise at its live
// value — one part held at a time, each written with a level of its keys
// (the aliases follow in levels of their own size). The new manifest names
// only the new files; the old parts and levels go after its rename. Dead rows
// (removed, or re-added later) are dropped.
fn store_columnar_gc(mut ms MemStore) ! {
	store_columnar_commit(mut ms)!
	store_columnar_merge_drop(mut ms)
	if ms.cold == unsafe { nil } {
		return
	}
	st := ms.cold
	mut w := ColRewrite{}
	for h in ms.erased_order {
		w.erased << [h, ms.erased[h] or { '' }]
	}
	top := st.levels.len - 1
	for i, l in st.levels {
		for j in 0 .. l.ndo {
			rec := l.doc_order_rec(j)
			k := l.doc_key_at(rec)
			if i < top && !st.doc_home(k, i) {
				continue
			}
			blob := l.doc_blob_at(rec)
			body := store_columnar_row_text(mut ms, k, l.doc_root_at(rec), blob) or {
				w.abandon()
				return err
			}
			w.keys << k
			w.bodies << body
			w.blobs << blob
			if w.keys.len >= store_columnar_part_rows {
				w.flush(mut ms, false) or {
					w.abandon()
					return err
				}
			}
		}
	}
	for i, l in st.levels {
		for j in 0 .. l.nao {
			name := l.alias_name_at(l.alias_order_rec(j))
			if i < top && !st.alias_home(name, i) {
				continue
			}
			w.als << ColdAlias{
				name:  name
				value: st.alias_value(name) or { continue }
			}
			if w.als.len >= store_columnar_part_rows {
				w.flush(mut ms, false) or {
					w.abandon()
					return err
				}
			}
		}
	}
	w.flush(mut ms, w.levels.len == 0) or {
		w.abandon()
		return err
	}
	gc_text := store_columnar_manifest_text(ms, w.parts, w.schemas, w.names, w.sums)
	gc_before := store_columnar_s3_named_now(ms)
	store_columnar_s3_publish(mut ms, w.fresh, w.names, gc_text) or {
		w.abandon()
		return err
	}
	store_columnar_manifest_write(ms, gc_text, true) or {
		w.abandon()
		return err
	}
	mut c := ms.col
	old := c.parts.clone()
	c.parts = w.parts
	c.schemas = w.schemas
	c.cache_n = -1
	c.cache_keys = []string{}
	c.cache_docs = []string{}
	store_columnar_adopt(mut ms, w.levels, w.names, w.sums, w.fresh)
	for p in old {
		os.rm(store_columnar_part_path(ms, p.n)) or {}
	}
	ms.columnar_pushdown = store_columnar_promoted_count(ms) > 0
	store_columnar_s3_retire(mut ms, gc_before, false)
	store_lineage_seal(mut ms, ms.refs_crc, true)
}

// ── cx-platform-store#26 over s3: the parts layout on an object store ───────
//
// A columnar table over s3 is the local layout (parts under a manifest, the key
// index levels as the cold tier) held in a per-open CACHE directory and
// published object for object: a commit writes its part and level files in the
// cache, PUTs each as `<key><suffix>` (`<key>.part-<n>.<ext>`, `<key>.level-<n>`),
// then PUTs the manifest as `<key>.manifest` — the commit point on the object
// store — and only then renames the cache's manifest. No commit re-PUTs a row an
// earlier commit wrote, and an open table holds no committed row in memory. The
// objects a commit's manifest no longer names (merged-away levels, gc'd parts,
// a converted one-object table) are removed after it. An open GETs the manifest
// and every object it names into the cache; a table written as ONE object (the
// earlier layout, `<key>` + `<key>.cxstore-aliases`) opens from that object and
// converts at its first commit. ms.root stays '' (the store has no local path:
// sharing, the lineage medium and the sidecar features read it so).

// store_col_root — the path the columnar layout's files hang off: the local
// table's path, or an s3 table's cache path.
fn store_col_root(ms &MemStore) string {
	return if ms.columnar_cache != '' { ms.columnar_cache } else { ms.root }
}

// store_columnar_s3_cache_init gives an s3 table its cache directory and the
// local layout's state (once per open).
fn store_columnar_s3_cache_init(mut ms MemStore) ! {
	if ms.columnar_cache != '' {
		return
	}
	safe := ms.columnar_s3_key.replace('/', '_')
	dir := os.join_path(os.temp_dir(), 'cxcol_s3_${os.getpid()}_${u64(voidptr(&ms))}_${safe}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { return error('columnar ${ms.url}: cache ${dir}: ${err.msg()}') }
	ms.columnar_cache = os.join_path(dir, store_columnar_s3_base)
	if ms.col == unsafe { nil } {
		ms.col = &ColState{}
	}
}

// the cache's file base: every cache file is `t<suffix>`, its object `<key><suffix>`
const store_columnar_s3_base = 't'

fn store_columnar_s3_object(ms &MemStore, file string) string {
	return ms.columnar_s3_key + os.base(file)[store_columnar_s3_base.len..]
}

// store_columnar_s3_named — the cache file names a manifest text names (its
// parts and levels).
fn store_columnar_s3_named(text string, ext string) []string {
	mut out := []string{}
	mut i := 0
	for i < text.len {
		nl := text.index_after('\n', i) or { break }
		line := text[i..nl]
		i = nl + 1
		f := line.split('\t')
		match f[0] {
			'S' {
				if f.len == 2 {
					i += f[1].int() + 1
				}
			}
			'P' {
				if f.len == 4 {
					out << '${store_columnar_s3_base}.part-${f[1]}.${ext}'
				}
			}
			'L' {
				if f.len == 3 {
					out << f[2]
				}
			}
			else {}
		}
	}
	return out
}

fn store_columnar_ext(ms &MemStore) string {
	return if ms.encoding == 'arrow-ipc' { 'arrow' } else { 'parquet' }
}

// store_columnar_s3_publish PUTs a commit's new files (those still in the
// cache: a level merged away within the commit is gone) and then its manifest
// — the commit point. A failed PUT is the commit's failure.
fn store_columnar_s3_publish(mut ms MemStore, fresh []string, names []string, manifest string) ! {
	mut s3 := ms.columnar_s3 or { return }
	for p in fresh {
		// a level merged away inside this commit is never published
		if !os.exists(p) || (store_columnar_file_kind(store_columnar_s3_base, os.base(p)) == 'level'
			&& os.base(p) !in names) {
			continue
		}
		b := os.read_bytes(p) or { return error('columnar ${ms.url}: cache read ${p}: ${err.msg()}') }
		st, ok := s3.store(store_columnar_s3_object(ms, p), b)
		if !ok || (st != 200 && st != 201) {
			return error('columnar s3 put status ${st} for ${store_columnar_s3_object(ms, p)}')
		}
	}
	st, ok := s3.store(ms.columnar_s3_key + store_columnar_manifest_suffix, manifest.bytes())
	if !ok || (st != 200 && st != 201) {
		return error('columnar s3 manifest put status ${st} for ${ms.url}')
	}
}

// store_columnar_s3_named_now — the cache file names the table's committed
// state names (its parts and its levels).
fn store_columnar_s3_named_now(ms &MemStore) map[string]bool {
	mut out := map[string]bool{}
	if ms.col == unsafe { nil } {
		return out
	}
	for p in ms.col.parts {
		out[os.base(store_columnar_part_path(ms, p.n))] = true
	}
	if ms.cold != unsafe { nil } {
		for nm in ms.cold.names {
			out[nm] = true
		}
	}
	return out
}

// store_columnar_s3_retire removes the objects of `before` the committed state
// no longer names, and a converted one-object table's object and sidecar.
// Best effort: the manifest already names none of them.
fn store_columnar_s3_retire(mut ms MemStore, before map[string]bool, converted bool) {
	mut s3 := ms.columnar_s3 or { return }
	now := store_columnar_s3_named_now(ms)
	for nm, _ in before {
		if nm !in now {
			s3.remove(ms.columnar_s3_key + nm[store_columnar_s3_base.len..])
		}
	}
	if converted {
		s3.remove(ms.columnar_s3_key)
		s3.remove(ms.columnar_s3_key + store_columnar_alias_suffix)
	}
}

// store_columnar_s3_cache_drop removes an s3 table's cache at its close.
fn store_columnar_s3_cache_drop(mut ms MemStore) {
	if ms.columnar_cache == '' || ms.columnar_s3 == none {
		return
	}
	os.rmdir_all(os.dir(ms.columnar_cache)) or {}
}
