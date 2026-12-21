module store
import code {
	crypto_random_octets,
	cx_code_tier2_hash,
	render_canonical,
}

import cx
import cxstore
import crypto.sha256
import encoding.hex
import sync.stdatomic
import time

// store_objgraph.v — #129-A: the LIVE in-memory object-graph storage layer for
// the cxpack backend. Docs are content-addressed into the cxstore subtree object
// graph (cxstore.store_document) inside a live in-memory ObjectSink, and
// reconstructed on read (cxstore.load_document_from + render_canonical). So
// cross-document subtree dedup and modify structural sharing hold IN MEMORY, not
// only in the persisted pack: the sink holds each shared subtree object once, and
// `docs` is never populated for this backend.
//
// These accessors abstract local doc storage over the two models (object graph
// vs the flat `docs` text map) so the store ops route through one surface.
// Remote backends are handled separately (store_remote_active) and never reach
// here.

// store_objgraph_active reports whether a local store keeps its docs as a live
// object graph rather than the flat `docs` text map.
fn store_objgraph_active(ms &MemStore) bool {
	// mem://, cxpack://, cxobj:// all keep docs as the content-addressed subtree
	// object graph (subtree is the default model — spec §1/§5). mem has no durable
	// backend (the in-memory sink IS the store); file:// stays the document model
	// (flat index); remote byte-source backends route via store_remote.
	// Name-keyed for the writable object substrates (mem/cxpack/cxobj/s3);
	// plus any LOCAL store carrying an obj_backend (e.g. the B3 read-only remote
	// subtree reader over http). cxpack uses obj_pack (not obj_backend), so
	// the name check is still required for it.
	//
	// A cx-store:// CLIENT also carries an obj_backend (a RemoteObjectBackend), but it
	// ALSO sets `remote` (the daemon serves the authoritative catalog — list/iter/
	// query/modify). For it the object wire is reached through a dedicated put/get
	// intercept (store_objwire_client), NOT this local object-graph path, so exclude
	// remote-backed object backends here (obj_backend present AND remote set).
	return ms.backend == 'mem' || ms.backend == 'cxpack' || ms.backend == 'cxobj'
		|| ms.backend == 's3'
		|| (ms.obj_backend != none && ms.remote == unsafe { nil })
}

// store_doc_present reports whether a local store holds a doc at `hash`.
fn store_doc_present(ms &MemStore, hash string) bool {
	// #628: reads on a possibly-shared store serialize on the reentrant
	// op-lock too — a V map read racing a sibling handle's rehash is UB.
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	if store_objgraph_active(ms) {
		return store_has_root(ms, hash)
	}
	return store_docmap_has(ms, hash)
}

// store_doc_node returns the document node of a locally-held doc — what
// store_decode_doc(store_doc_text(ms, hash)) answers, without the round trip
// through text: an object-graph document is the element its objects
// reconstruct (the stored ast_bin nodes), which IS the parse of the canonical
// text it renders to (the content hash is that text's), so a read pays
// neither the render nor the parse (cx-platform-store#43: the two were ~30 %
// of every scanned document). A whole or `document`-model object is stored as
// its canonical bytes and is parsed; a docs-map doc is its text, parsed.
fn store_doc_node(ms &MemStore, hash string) !cx.Node {
	{
		mut mc := unsafe { ms }
		stdatomic.add_u64(&mc.doc_loads, 1)
	}
	if store_objgraph_active(ms) && ms.model != 'document' {
		mut m := unsafe { ms }
		store_lock_enter(mut m)
		root := store_root(ms, hash) or {
			store_lock_exit(mut m)
			return error('E_STORE_NOT_FOUND: ${hash}')
		}
		if !store_whole_doc_root(hash, root) {
			getter := store_load_getter(ms)
			doc := cxstore.load_document_from(getter, root) or {
				store_lock_exit(mut m)
				return error('object graph: doc ${hash} failed to reconstruct (corrupt/missing object): ${err.msg()}')
			}
			store_lock_exit(mut m)
			if doc.elements.len == 0 {
				return error('object graph: doc ${hash} reconstructed to an empty document')
			}
			return doc.elements[0]
		}
		store_lock_exit(mut m)
	}
	return store_decode_doc(store_doc_text(ms, hash)!)
}

// store_cold_doc_node — store_doc_node for a cold document whose root the caller read at
// its record (the column cache's visit walks each level's records): the same node, with no
// search of the cold index by the key — a search's blocks filled the cold block cache once
// a document (https://github.com/cx-home/cx-platform-store/issues/171). Any other store
// (a docs map, the document model, a local columnar table, a whole-document root) reads
// as store_doc_node does.
fn store_cold_doc_node(ms &MemStore, hash string, cold_root []u8) !cx.Node {
	// a key the hot tier holds again (an overwrite of a cold key, a ref advanced) reads its hot
	// root, as store_root answers it first
	root := ms.obj_roots[hash] or { cold_root }
	if root.len == 0 || !store_objgraph_active(ms) || ms.model == 'document'
		|| ms.col != unsafe { nil } || store_whole_doc_root(hash, root) {
		return store_doc_node(ms, hash)
	}
	{
		mut mc := unsafe { ms }
		stdatomic.add_u64(&mc.doc_loads, 1)
	}
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	getter := store_graph_getter(ms)
	doc := cxstore.load_document_from(getter, root) or {
		store_lock_exit(mut m)
		return error('object graph: doc ${hash} failed to reconstruct (corrupt/missing object): ${err.msg()}')
	}
	store_lock_exit(mut m)
	if doc.elements.len == 0 {
		return error('object graph: doc ${hash} reconstructed to an empty document')
	}
	return doc.elements[0]
}

// store_doc_text returns the canonical TEXT of a locally-held doc. For the
// object-graph backend it reconstructs from the live sink and re-renders
// canonical (reproducing the stored bytes, so the content hash is preserved); a
// present-but-unreconstructable doc is a HARD integrity error (#129-C), never a
// silent miss. Callers MUST check store_doc_present first for absence semantics.
fn store_doc_text(ms &MemStore, hash string) !string {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	if store_objgraph_active(ms) {
		stdatomic.add_u64(&m.doc_texts, 1)
		root := store_root(ms, hash) or { return error('E_STORE_NOT_FOUND: ${hash}') }
		// Resolve objects through the universal ObjectBackend seam (#76): the live
		// in-memory graph FIRST (just-written docs), then the durable backend (every
		// persisted object, incl. after a reopen when the sink starts empty). The same
		// composite reader serves mem, the lazy disk backends, and cxpack alike.
		getter := store_graph_getter(ms)
		if ms.model == 'document' {
			// Degenerate model (spec §2/§4.6): the doc IS a single raw object (its
			// canonical bytes), not a decomposed graph — return it verbatim.
			payload := getter.get(root) or {
				return error('object graph: document ${hash} object missing/corrupt')
			}
			return payload.bytestr()
		}
		if store_whole_doc_root(hash, root) {
			// Stream 20: a subject-bearing doc is stored WHOLE (one sealed
			// object — structural sharing never crosses the shred boundary);
			// self-identifying: the root object's key IS the doc hash. A
			// failed open classifies from EVIDENCE (M29): shredded iff a
			// journaled erasure record covers the address, unavailable
			// fail-closed otherwise — never guessed from key absence alone.
			payload := getter.get(root) or {
				return error(store_shredded_read_err(mut m, hash, root))
			}
			return payload.bytestr()
		}
		doc := cxstore.load_document_from(getter, root) or {
			return error('object graph: doc ${hash} failed to reconstruct (corrupt/missing object): ${err.msg()}')
		}
		if doc.elements.len == 0 {
			return error('object graph: doc ${hash} reconstructed to an empty document')
		}
		return render_canonical(doc.elements[0])
	}
	return store_docmap_text(mut m, hash)
}

// store_docmap_text answers the stored text of a docs-map store's live doc:
// the hot map's, or — on a local columnar table — its committed part row
// (cx-platform-store#26 slice 3), read and integrity-checked there. Caller
// holds the op lock.
fn store_docmap_text(mut ms MemStore, hash string) !string {
	if body := ms.docs[hash] {
		return body
	}
	$if cxstore_columnar ? {
		if ms.col != unsafe { nil } && ms.cold != unsafe { nil } && hash !in ms.cold_dead {
			return store_columnar_cold_text(mut ms, hash)
		}
	}
	return error('E_STORE_NOT_FOUND: ${hash}')
}

// store_put_canonical stores canonical doc TEXT locally under `hash` — into the
// live object graph (cxpack) or the docs map. Idempotent: re-putting an existing
// hash is a no-op (content-addressed). Appends to doc_order on first insert.
// Returns true iff the doc was newly inserted (so the caller persists only on a
// real change).
fn store_put_canonical(mut ms MemStore, hash string, canonical string) !bool {
	return store_put_canonical_doc(mut ms, hash, canonical, false, cx.Document{})
}

// store_put_canonical_doc — store_put_canonical with the canonical text's
// parse already in hand (parsed = true), made before the op-lock by the
// put-doc verb (cx-platform-store#17).
fn store_put_canonical_doc(mut ms MemStore, hash string, canonical string, parsed bool, pre cx.Document) !bool {
	return store_put_canonical_doc_k(mut ms, hash, canonical, parsed, pre, ColdKnown{})
}

// store_put_canonical_doc_k — store_put_canonical_doc with the address's
// cold-stack presence read ahead (cx-platform-store#26; ColdKnown)
fn store_put_canonical_doc_k(mut ms MemStore, hash string, canonical string, parsed bool, pre cx.Document, k ColdKnown) !bool {
	// the parse as its elements, and as a whole Document only when it has more
	// (a prolog or a doctype) — made on the heap then, as PutPrep holds it
	mut full := unsafe { &cx.Document(nil) }
	if pre.prolog.len > 0 || store_doc_has_doctype(pre) {
		full = &cx.Document{
			...pre
		}
	}
	return store_put_canonical_doc_g(mut ms, hash, canonical, parsed, pre.elements, full,
		k, unsafe { nil }, false)
}

// store_doc_has_doctype — the document declares a doctype
fn store_doc_has_doctype(d cx.Document) bool {
	if _ := d.doctype {
		return true
	}
	return false
}

// store_put_canonical_doc_g — store_put_canonical_doc_k for a document whose
// object graph a put-docs batch built on its prep workers (cx-platform-store#57;
// DocGraph, store_put_docs_graphs): the store's sink takes the built objects
// it does not hold, in the order the document's own puts would have made them,
// and the document's root is the built one. `g` nil or not built: the graph is
// built here, as before. cx-platform-store#99: the parsed document comes as
// a prepared document holds it (PutPrep): its elements, and the whole
// Document only when it has a prolog or a doctype (`full`, else nil) — a
// cx.Document by value, or a local one whose address is taken, is a
// 272-byte collected copy a document. `kept`: the order list keeps `hash`
// itself, not a copy (store_kept) — a put-docs batch's own address on a local
// columnar table, whose commit empties the order list.
fn store_put_canonical_doc_g(mut ms MemStore, hash string, canonical string, parsed bool, elems []cx.Node, full &cx.Document, k ColdKnown, g &DocGraph, kept bool) !bool {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if store_objgraph_active(ms) {
		// P27X READ: the put's steps in an append's stepped hold (g_ap_put_t:
		// the mark the put-doc branch left)
		mut apt := if ms.ap_take == 3 { g_ap_put_t } else { u64(0) }
		if ms.ap_take == 3 {
			pa_count_has_root(ms, hash, k) // P26X (CX_2037_PREANS): counted
		}
		if store_has_root_k(ms, hash, k) {
			if apt > 0 {
				stdatomic.add_u64(&g_ap_put_dup, 1)
				g_ap_put_t = ap_put(ms, 1, apt)
			}
			return false
		}
		apt = ap_put(ms, 1, apt)
		store_erased_clear_local(mut ms, hash) // an insert supersedes a tombstone (§7b.1)
		if ms.model == 'document' {
			// Degenerate model (spec §2/§4.6): store the whole canonical doc as ONE
			// object ("don't decompose"); no cross-subtree dedup, simplest/perf form.
			// Same store-key (doc hash) as subtree → model is invisible to the API.
			root := ms.obj_sink.put(canonical.bytes())
			store_root_insert_new(mut ms, hash, root, false)
			store_feed_append(mut ms, 'docs', 'insert', '', hash, root)
			return true
		}
		doc := if parsed {
			if !isnil(full) {
				*full
			} else {
				cx.Document{
					elements: elems
				}
			}
		} else {
			cx.parse(canonical) or {
				return error('object graph: undecodable canonical for ${hash}: ${err.msg()}')
			}
		}
		root := if g != unsafe { nil } && g.built && parsed {
			ms.obj_sink.absorb(g.sink)
			unsafe { g.root }
		} else {
			if ms.ap_take == 3 {
				stdatomic.add_u64(&g_ap_ul_graphs, 1)
			}
			cxstore.store_document(mut ms.obj_sink, doc, cxstore.default_fanout)
		}
		apt = ap_put(ms, 2, apt)
		store_root_insert_new(mut ms, hash, root, false)
		store_feed_append(mut ms, 'docs', 'insert', '', hash, root)
		store_follow_fresh(mut ms, hash, doc)
		if apt > 0 {
			g_ap_put_t = ap_put(ms, 3, apt)
		}
		return true
	}
	if !store_docmap_has_k(ms, hash, k) {
		store_erased_clear_local(mut ms, hash)
		ksub := store_put_stage_sub(mut ms, put_stage_keys)
		ms.docs[hash] = canonical
		pel := if !isnil(full) { full.elements } else { elems }
		if parsed && ms.col != unsafe { nil } && pel.len == 1
			&& (isnil(full) || full.prolog.len == 0) {
			// cx-platform-store#29: the row's node, not a whole Document a key
			mut c := ms.col
			c.nodes[hash] = pel[0]
		}
		if kept {
			ms.doc_order << store_kept(hash)
		} else {
			ms.doc_order << hash
		}
		store_put_stage_back(mut ms, ksub)
		// cx-platform-store#99: no empty root list and no read-ahead built
		// a document (store_no_root, store_no_known)
		asub := store_put_stage_sub(mut ms, put_stage_acts)
		store_feed_append_k(mut ms, 'docs', 'insert', '', hash, store_no_root, store_no_known)
		store_put_stage_back(mut ms, asub)
		return true
	}
	return false
}

// ── F1' OPAQUE documents (blobs): identity = hash of the RAW bytes ──────────
// store_put_blob_local stores raw bytes under their raw-hash key —
// content-addressed, byte-exact, never canonicalized (CX code, images, plain
// text). Idempotent (dedup by key). The key self-verifies: every READ
// re-checks key == hash(raw) in store_get_blob_local, so the skip-verify
// class the retired code-record kind carried cannot exist for blobs.
fn store_put_blob_local(mut ms MemStore, raw string) !string {
	// the string's own bytes, hashed and kept by the sink as they are (a
	// string is immutable): a blob is not copied (cx-platform-store#151 P9 —
	// a run object's seal copied each blob three times)
	view := unsafe { raw.str.vbytes(raw.len) }
	key := cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(view).hex())
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if store_root_is_blob(ms, key) {
		return key // content-addressed dedup: same bytes, same key, no-op
	}
	store_erased_clear_local(mut ms, key)
	if store_objgraph_active(ms) {
		leaf := ms.obj_sink.put_owned(view)
		if !store_root_put(mut ms, key, leaf, true, true) {
			ms.blob_kind[key] = true
		}
	} else {
		if !store_docmap_has(ms, key) {
			ms.docs[key] = raw
			ms.doc_order << key
		}
		ms.blob_kind[key] = true
	}
	store_feed_append(mut ms, 'docs', 'insert', '', key, []u8{})
	return key
}

// store_put_blob_named — store_put_blob_local of a blob whose SHA-256 the
// caller made (`digest`, 32 bytes): a background seal hashes its run blobs in
// its worker, so the op-lock holder that adopts them hashes nothing
// (cx-platform-store#151 P12). The key is the one store_put_blob_local makes.
fn store_put_blob_named(mut ms MemStore, raw string, digest []u8) !string {
	if digest.len != 32 {
		return store_put_blob_local(mut ms, raw)
	}
	view := unsafe { raw.str.vbytes(raw.len) }
	key := cx.cx_tag_address(cx.cx_default_hash_algo, digest.hex())
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if store_root_is_blob(ms, key) {
		return key
	}
	store_erased_clear_local(mut ms, key)
	if store_objgraph_active(ms) {
		leaf := ms.obj_sink.put_owned_named(view, digest)
		if !store_root_put(mut ms, key, leaf, true, true) {
			ms.blob_kind[key] = true
		}
	} else {
		if !store_docmap_has(ms, key) {
			ms.docs[key] = raw
			ms.doc_order << key
		}
		ms.blob_kind[key] = true
	}
	store_feed_append(mut ms, 'docs', 'insert', '', key, []u8{})
	return key
}

// store_get_blob_local returns the raw bytes at a blob key, VERIFYING
// key == hash(raw) at the read boundary (F1': every storage path verifies —
// this per-read check also covers the flat-index replay path, which has no
// error return of its own). Absent-or-not-a-blob → a NOT_FOUND-classed
// error; a rehash mismatch → an INTEGRITY-classed error (the verb layer maps
// on the message class).
//
// The result is the caller's own copy, with a NUL after it (cx-platform-store#189): it becomes a
// cx value (store-get-blob), leaves the store (the blob source), is kept by a migrate's
// destination or parsed (a computation's def), and a cx value can reach any C call. The
// integrity rehash still hashes the bytes where they lie; only the result is copied.
fn store_get_blob_local(ms &MemStore, key string) !string {
	return store_get_blob_local_at(ms, key, false)
}

// store_get_blob_local_view — store_get_blob_local without the copy, for the journal-run
// readers ONLY (a sealed run's object, its catalog, a miss sidecar), which decode the bytes
// (cx-platform-store#189: a sealed run's read, 205 KB a run). The bytes are valid while the
// caller holds them, have NO NUL after them, and are never handed to a cx value; a reader that
// keeps a part of them (a sealed run's frames keep their payloads) keeps the whole object alive.
fn store_get_blob_local_view(ms &MemStore, key string) !string {
	return store_get_blob_local_at(ms, key, true)
}

fn store_get_blob_local_at(ms &MemStore, key string, view bool) !string {
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	if !store_root_is_blob(ms, key) {
		return error('E_STORE_NOT_FOUND: ${key}')
	}
	raw := if store_objgraph_active(ms) {
		root := store_root(ms, key) or { return error('E_STORE_NOT_FOUND: ${key}') }
		getter := store_graph_getter(ms)
		// a caller's blob read keeps nothing in the page cache (cx-platform-store#200): the
		// cache (bounded by entries, not bytes) kept the whole object for the life of the
		// handle — 60 reads of 65 KB blobs held 3.9 MB. A view read (the journal-run readers,
		// which may read a run's object again) still fills it.
		if !view {
			cold_nofill_enter()
		}
		// an object the pack keeps is read as the caller's own bytes, a NUL after them: the
		// blob is those bytes, not a second copy (a read allocates the object once, #189)
		mut own := false
		mut payload := []u8{}
		if !view {
			if p := StoreGraphGetter{
				ms: ms
			}.get_own(root) {
				payload = unsafe { p }
				own = true
			}
		}
		mut found := own
		if !own {
			if p := getter.get(root) {
				payload = unsafe { p }
				found = true
			}
		}
		if !view {
			cold_nofill_exit()
		}
		if !found {
			return error('E_STORE_INTEGRITY_MISMATCH: blob object missing for ${key}')
		}
		// a view: the object's bytes as the blob, not copied (cx-platform-store#189); any
		// other caller gets its own copy, with a NUL after it
		if view || own {
			unsafe { tos(payload.data, payload.len) }
		} else {
			payload.bytestr()
		}
	} else {
		store_docmap_text(mut m, key)!
	}
	// the blob's bytes are hashed where they lie: raw.bytes() copied the whole blob for it
	// (cx-platform-store#189: a sealed run's read, 205 KB a run)
	rehash := cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(unsafe { raw.str.vbytes(raw.len) }).hex())
	if rehash != key {
		return error('E_STORE_INTEGRITY_MISMATCH: blob ${key} rehashes to ${rehash}')
	}
	return raw
}

// store_erase_doc_local — the ONE doc-level lawful-shred funnel (xsp store
// profile §7b.1; stream 20 mounts the SEK key hierarchy UNDER this same
// funnel later). It destroys the doc entry AND records the attributed
// tombstone in the same act. Returns false when the hash is already erased
// (idempotent — `deduped`, never a second destructive act). Erasing an
// ABSENT doc still records the tombstone: a replica applying a shred for a
// doc it never held converges to the same erased answer, not to not-found.
fn store_erase_doc_local(mut ms MemStore, hash string, tombstone string) bool {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if hash in ms.erased {
		return false
	}
	mut root := []u8{}
	if store_objgraph_active(ms) {
		if r := store_root(ms, hash) {
			root = r.clone()
		}
		store_root_delete(mut ms, hash)
		// the tombstone text rides the object layer as one more
		// content-addressed leaf (the alias-name precedent), so every
		// object-graph substrate persists it through the ordinary sink
		// staging and the E manifest record resolves it on replay.
		ms.obj_sink.put(tombstone.bytes())
	} else {
		store_docmap_delete(mut ms, hash)
	}
	// F1': erased opaque docs drop their kind mark too (put-blob dedup must
	// never hit an erased entry).
	ms.blob_kind.delete(hash)
	ms.has_removals = true // the doc's removal rides the ordinary T path
	ms.erased[hash] = tombstone
	ms.erased_order << hash
	if root.len > 0 {
		ms.erased_roots[root.hex()] = hash
	}
	ms.erased_dirty << hash
	store_feed_append(mut ms, 'docs', 'erase', '', hash, root)
	return true
}

// store_erased_clear_local removes an erased record when a later put
// re-lands the same content — the insert SUPERSEDES the tombstone (§7b.1:
// erasure destroys what was held, it does not censor future acts; the
// lineage records both). Caller holds the op lock.
fn store_erased_clear_local(mut ms MemStore, hash string) {
	ms.erased_lazy.delete(hash) // cx-platform-store#115 S3
	if hash !in ms.erased {
		return
	}
	ms.erased.delete(hash)
	idx := ms.erased_order.index(hash)
	if idx >= 0 {
		ms.erased_order.delete(idx)
	}
	mut dead_roots := []string{}
	for rh, dh in ms.erased_roots {
		if dh == hash {
			dead_roots << rh
		}
	}
	for rh in dead_roots {
		ms.erased_roots.delete(rh)
	}
	// The superseding put's own D record clears the tombstone on replay
	// (replay order decides — the T re-put precedent), so a clear emits no
	// line of its own; dropping the manifested mark is what lets a LATER
	// re-erase emit a fresh operative E record.
	ms.erased_manifested.delete(hash)
}

// store_erase_tombstone builds the attributed `[erased …]` tombstone's
// canonical text — the §6 ruled shape `[erased subject? at= authority=
// actor= shred-request=]` (who erased, under what authority, when —
// attribution always survives). `subject` is deliberately never emitted:
// post-shred the substrate names the subject only from the journaled
// record (§4); the tombstone lives in the substrate. `hash`/`root` lead as
// addressing mechanics (`root`, the former doc root, rides for the
// object-wire discriminator); `authority` is omitted when unclaimed (the
// pre-§6 xsp erase arm — the shred walk always claims one).
fn store_erase_tombstone(hash string, root []u8, at string, actor string, authority string, request string) string {
	mut attrs := [
		cx.Attribute{
			name:  'hash'
			value: cx.sv_of(hash)
		},
	]
	if root.len > 0 {
		attrs << cx.Attribute{
			name:  'root'
			value: cx.sv_of(root.hex())
		}
	}
	attrs << cx.Attribute{
		name:  'at'
		value: cx.sv_of(at)
	}
	if authority != '' {
		attrs << cx.Attribute{
			name:  'authority'
			value: cx.sv_of(authority)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'shred-request'
		value: cx.sv_of(request)
	}
	return render_canonical(cx.mk_element(cx.Element{
		name:  'erased'
		attrs: attrs
	}))
}

// store_delete_local removes a doc from local storage (object graph or docs map)
// and from doc_order. Object-graph objects left unreferenced are reclaimed at
// compaction (content-addressed; a shared object stays live for other docs).
fn store_delete_local(mut ms MemStore, hash string) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if store_objgraph_active(ms) {
		// (store_root_delete keeps the #603 scan cursor aligned)
		store_root_delete(mut ms, hash)
	} else {
		// (store_docmap_delete keeps the #603 scan cursor aligned)
		store_docmap_delete(mut ms, hash)
	}
	// F1': drop the opaque-kind mark too, or a later put-blob of the same
	// bytes would dedup against a deleted entry and never re-add it.
	ms.blob_kind.delete(hash)
	// #603: arm the tombstone scan on the next delta.
	ms.has_removals = true
	store_feed_append(mut ms, 'docs', 'retract', '', hash, []u8{})
}

// ── E3 lineage (#708 + I5 stream-4 W4) ───────────────────────────────────────
//
// StoreAdvance is one recorded act on a mount: a doc insert/retract (the docs
// plane is ONE stream) or a named-ref/alias advance/retract (per-name
// streams). `pos` is the dense per-stream E3 position ("v17" = the 17th
// advance of that ref); re-pointing a ref at its current target IS an advance
// and branch-force advances APPEAR (an invisible force-move hollows the audit
// story — semantic_value_model §4).
struct StoreAdvance {
	plane string // 'docs' | 'refs' | 'aliases'
	kind  string // 'insert' | 'retract' | 'advance'
	name  string // ref/alias name; '' on the docs plane
	hash  string // doc hash (docs) / alias target (aliases); '' on refs
	root  []u8   // object root digest (docs/refs planes; empty on docs-map backends)
	pos   i64
mut:
	// cx-platform-store#27 (STORE27-1): an aliases-plane act's position on
	// the plane's one stream (store_alias_plane_key) — dense over every
	// alias act, as the docs plane's; 0 on the other planes
	ppos i64
}

// store_alias_plane_key is the aliases plane's one stream (cx-platform-store#27):
// a head set names it in place of one stream per alias, so its size does not
// depend on how many aliases a store has advanced. Each alias keeps its own
// stream (`aliases/<name>`) in the lineage as well.
const store_alias_plane_key = 'aliases'

fn store_feed_stream_key(plane string, name string) string {
	if plane == 'docs' {
		return 'docs'
	}
	c1_join()
	return plane + '/' + name
}

// store_feed_append records one live act. Callers hold the op lock (every
// funnel below enters it reentrantly).
fn store_feed_append(mut ms MemStore, plane string, kind string, name string, hash string, root []u8) {
	store_feed_append_k(mut ms, plane, kind, name, hash, root, ColdKnown{})
}

// store_feed_append_k — store_feed_append with the stream's sealed head read
// ahead (cx-platform-store#26; ColdKnown)
fn store_feed_append_k(mut ms MemStore, plane string, kind string, name string, hash string, root []u8, k ColdKnown) {
	if plane == 'aliases' && name.starts_with(grp_local_alias_prefix) {
		// a replication group's own bookkeeping (each voter's applied index,
		// one request id per append) is the voter's, not the store's
		// history: off the lineage, so a store-advert's head set does not
		// grow by one stream per append (cx-private#784 M3: 260 KB signed
		// and sent at every attach after 2,000 appends)
		return
	}
	// cx-platform-store#99: the key is built in the store's one buffer and
	// read through a view; the head map keeps its own copy at its insert
	key := store_feed_stream_key_in(mut ms.feed_key, plane, name)
	pos := store_adv_head_k(ms, key, k) + 1
	ms.adv_pos[key] = pos
	if plane == 'refs' {
		ms.adv_refs[name] = true
	}
	mut ppos := i64(0)
	if plane == 'aliases' {
		ppos = store_adv_head(ms, store_alias_plane_key) + 1
		ms.adv_pos[store_alias_plane_key] = ppos
	}
	a := StoreAdvance{
		plane: plane
		kind:  kind
		name:  name
		hash:  hash
		root:  root
		pos:   pos
		ppos:  ppos
	}
	if ms.advances.len == ms.advances.cap {
		store_adv_grows++
	}
	ms.advances << a
	if kind == 'erase' {
		ms.vis_gen++ // #1939: the class replication sinks hold no erased content
	}
	// FL-1 (#764): the same act lands in the durable lineage sidecar —
	// append-ordered, BEFORE the caller's state append — so positions
	// survive restart (a no-op while lineage_active is false: seeding,
	// read-only handles, substrates with no local root).
	store_lineage_append(mut ms, a)
}

// store_feed_seed compacts the just-loaded snapshot into the lineage: one
// insert per live doc (doc_order = the canonical snapshot order), one advance
// per named ref and alias — the store's honest history-compacted-to-snapshot
// form (`changes-since` from the empty cursor ≡ a one-time [?for], the
// live-modes equivalence quartet). Since FL-1 (#764) this is the FIRST-BOOT
// path only (no persisted lineage yet — fresh store, upgraded store, or a
// discarded sidecar): store_feed_open reloads a verified sidecar instead,
// and the epoch token then survives restarts. Runs ONCE per MemStore (first
// open of a shared root); the epoch token marks the retention boundary.
fn store_feed_seed(mut ms MemStore) {
	if ms.feed_boot != '' {
		return
	}
	ms.feed_boot = store_feed_boot_token()
	for key in store_root_keys(ms) {
		mut root := []u8{}
		if r := store_root(ms, key) {
			root = r.clone()
		}
		if store_key_is_doc_address(key) {
			store_feed_append(mut ms, 'docs', 'insert', '', key, root)
		} else {
			// an untagged doc_order key is a named wire ref (refs-set)
			store_feed_append(mut ms, 'refs', 'advance', key, '', root)
		}
	}
	for name in store_alias_names(ms) {
		target := store_alias(ms, name) or { continue }
		store_feed_append(mut ms, 'aliases', 'advance', name, target, []u8{})
	}
	// erased tombstones compact into the seed as erase acts (after the
	// inserts, matching act order for any doc that was put-then-erased
	// before this boot): the from-empty replay tells the honest story.
	store_erased_settle(ms) // cx-platform-store#115 S3: their roots
	for hash in ms.erased_order {
		mut root := []u8{}
		for rh, dh in ms.erased_roots {
			if dh == hash {
				root = hex_decode_or_empty(rh)
			}
		}
		store_feed_append(mut ms, 'docs', 'erase', '', hash, root)
	}
}

fn hex_decode_or_empty(s string) []u8 {
	return hex.decode(s) or { []u8{} }
}

fn store_feed_boot_token() string {
	b := crypto_random_octets(8) or {
		return 'boot-${time.now().unix_nano()}'
	}
	return b.hex()
}

// store_ref_advance_local — the ONE live funnel for advancing a named wire
// ref (store-key → root; the refs-set verb on both the store HTTP plane and XSP
// listeners). Validate-then-apply stays the caller's job; this applies one
// advance and records it. A key that is a document's address (a tagged
// address: a remote put-doc-text lands its objects and then sets its
// address to its root) is a doc put, recorded as one (xsp_store_profile.md
// §5.3 `insert plane="docs"`, as a local put and the first-boot seed record
// it): an insert when the address is new, no act when it is stored already —
// never a named ref, so a head set does not grow by one stream per remote
// write (cx-platform-store#55: 20,019 ref streams after reference#22's write
// rows, built and signed at every attach).
fn store_ref_advance_local(mut ms MemStore, key string, root []u8) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	gen := ms.root_gen
	fresh := store_root_put(mut ms, key, root, false, true)
	if ms.root_gen != gen {
		store_tc_replaced(mut ms, key) // the key's columns are the old document's (area A3)
	}
	if store_key_is_doc_address(key) {
		if fresh {
			store_feed_append(mut ms, 'docs', 'insert', '', key, root)
		}
		return
	}
	store_feed_append(mut ms, 'refs', 'advance', key, '', root)
}

// store_key_is_doc_address — a store key that is a content address (a
// document's or a blob's), not a named ref: the first-boot seed's test
fn store_key_is_doc_address(key string) bool {
	cx.cx_parse_tagged_address(key) or { return false }
	return true
}

// store_alias_set_local / store_alias_delete_local — the ONE internal seam for
// mutating the live alias table (#603): they keep alias_order and the O(delta)
// flush discovery (alias_dirty / has_removals) aligned with the aliases map.
// Every live writer (the set/delete verbs, branch, migrate, tests poking a
// MemStore directly) routes here; load/replay paths set the maps directly and
// reseed the watermarks wholesale (store_graph_seed_watermarks) instead.
fn store_alias_set_local(mut ms MemStore, name string, hash string) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	store_alias_put(mut ms, name, hash)
	ms.alias_dirty << name
	store_feed_append(mut ms, 'aliases', 'advance', name, hash, []u8{})
}

// store_alias_set_local_known is store_alias_set_local for a caller that has
// just read the alias (store_alias_read): the put reuses that lookup.
fn store_alias_set_local_known(mut ms MemStore, name string, hash string, in_cold bool) {
	store_alias_set_local_known_k(mut ms, name, hash, in_cold, ColdKnown{})
}

// store_alias_set_local_known_k — `hk` is the alias stream's sealed head read
// ahead (cx-platform-store#26; ColdKnown)
fn store_alias_set_local_known_k(mut ms MemStore, name string, hash string, in_cold bool, hk ColdKnown) {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	store_alias_put_known(mut ms, name, hash, in_cold)
	ms.alias_dirty << name
	store_feed_append_k(mut ms, 'aliases', 'advance', name, hash, store_no_root, hk)
}

fn store_alias_delete_local(mut ms MemStore, name string) bool {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if !store_alias_remove(mut ms, name) {
		return false
	}
	ms.has_removals = true
	store_feed_append(mut ms, 'aliases', 'retract', name, '', []u8{})
	return true
}

// (The computation-identity-keyed code namespace — cx_code_store_put_def /
// cx_code_store_get_def / store_put_raw, the `code:` key prefix — is RETIRED
// under F1'/A3, 2026-08-08: code is an OPAQUE document, stored byte-exact by
// put-blob under the hash of its raw bytes. Computation identity remains the
// pure relation [$cx:computation-id] / cx_code_tier2_hash — an index/claim,
// never a storage key. Legacy code:-keyed records refuse loudly at load.)

// store_get_doc_tree answers get-doc's document for a local object-graph store whose root
// decomposes into objects (cx-platform-store#174, C1): the element its objects load to, which
// is the parse of the canonical text it renders to (store_doc_node), so the read pays no
// render, no rehash through text and no parse (88 MB -> the load's 22 MB + one node hash for a
// 12,000-child [index]). The address stays checked: every object a backend answers
// self-verifies its SHA-256 name (a corrupt or missing one fails the load), and the loaded
// tree's canonical node hash must equal the key (a root bound to another document's tree). `none` = take the text path: another backend, the
// document model, a whole-document root, or a load that failed (the text path then answers
// that integrity error as it always has).
fn store_get_doc_tree(ms &MemStore, hash string) ?cx.Node {
	if !store_objgraph_active(ms) || ms.model == 'document' {
		return none
	}
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	root := store_root(ms, hash) or {
		store_lock_exit(mut m)
		return none
	}
	whole := store_whole_doc_root(hash, root)
	store_lock_exit(mut m)
	if whole {
		return none
	}
	tree := store_doc_node(ms, hash) or { return none }
	// the address binds the key to this tree: a root a refs-set moved to another document's
	// (store_table_cols_test, #126's class) loads clean objects of the wrong document, so the
	// tree's own hash must be the key (no text: the canonical hash of the node itself)
	if (cx.cx_node_hash(tree) or { return none }) != hash {
		return none
	}
	return tree
}
