module cxstore

import os

// objectstore.v — the OBJECT-level storage seam (#76 / #129-E). The subtree
// object graph (object_model.md §4/§7) is content-addressed: every node, leaf and
// seq-node is one immutable object named by the SHA-256 of its bytes. Everything
// that consumes the graph — load_document_from, mark_live, object_graph_stats,
// collect_via — already does so through the abstract `Getter` (a `fn(hash) ?[]u8`),
// so READS are substrate-agnostic by construction. What was pack-only was the
// WRITE/RESOLVE pairing: objects were persisted with write_pack and resolved from
// a Store of local PackReaders.
//
// ObjectBackend closes that: a universal object-per-key surface (put/get/has by
// content hash) any substrate can implement — the local filesystem here
// (DirObjectBackend), an S3 bucket (key = hex(hash)), or a daemon serving one
// object per key. Because getter_of() adapts ANY ObjectBackend into the existing
// `Getter`, the full object-graph machinery (reconstruction, GC mark, dedup
// introspection) runs over a remote substrate UNCHANGED — the graph is no longer
// tied to local packs. The pack engine remains the local-batch optimization; this
// is the additive generalization, not a replacement.

// ObjectBackend — content-addressed object storage. The key of an object IS its
// content hash (object_name); identical payloads collapse to one object (dedup).
pub interface ObjectBackend {
	has_object(hash []u8) bool
	get_object(hash []u8) ?[]u8
	// object_count is the number of distinct objects the backend holds. Universal
	// across substrates (in-memory map size, on-disk object/row/key count), it is
	// the dedup observable the §129-D introspection and the per-substrate dedup
	// conformance gate (spec §6.2) read — a store of structurally-shared docs holds
	// strictly fewer objects than one of disjoint docs.
	object_count() int
mut:
	// put_object stores payload (a no-op if its hash is already present) and
	// returns its content hash. Errors only on a genuine substrate failure
	// (I/O / network), never on a logical duplicate.
	put_object(payload []u8) ![]u8
}

// KeyedObjectBackend — the RAW keyed storage seam (#229). Where ObjectBackend
// derives the key from the payload (content addressing + self-verification), a
// KeyedObjectBackend stores caller-keyed bytes verbatim: put_object_keyed writes
// `blob` under `key`, get_object_raw returns the stored bytes WITHOUT verifying
// they hash to the key. The key↔bytes relation is owned by the wrapping layer —
// the live consumer is EncryptingWrapper (encryption_wrapper.v), which keys AEAD
// envelopes by the PLAINTEXT content hash so the object graph, dedup and
// structural sharing are unchanged while the at-rest bytes are ciphertext.
// has_object/object_count keep their ObjectBackend meanings (keyed presence /
// distinct-key count), so a wrapper can satisfy ObjectBackend by delegation.
pub interface KeyedObjectBackend {
	has_object(hash []u8) bool
	object_count() int
	get_object_raw(key []u8) ?[]u8
mut:
	put_object_keyed(key []u8, blob []u8) !
}

// getter_of adapts any ObjectBackend into the `Getter` the graph readers take, so
// load_document_from / mark_live / object_graph_stats / collect_via all resolve
// objects from that backend with no change to their code.
pub fn getter_of(b ObjectBackend) Getter {
	return BackendGetter{
		b: b
	}
}

// BackendGetter is the Getter over an ObjectBackend (a struct, not a
// closure — #1381: the getter must dispatch through a vtable under wasm32).
pub struct BackendGetter {
	b ObjectBackend
}

pub fn (g BackendGetter) get(hash []u8) ?[]u8 {
	return g.b.get_object(hash)
}

// persist_objects flushes every object of a built graph (an ObjectSink produced
// by store_document) into a backend. The unit that bridges the in-memory build
// buffer to any durable/remote substrate. Idempotent per object (content-address
// dedup), so re-persisting a doc that shares subtrees with an already-stored one
// uploads only the new objects.
pub fn persist_objects(mut b ObjectBackend, sink ObjectSink) ! {
	for i in 0 .. sink.len() {
		b.put_object(sink.payload_at(i))!
	}
}

// persist_objects_from stages only the sink TAIL past `from` (#603): the
// sink's objects map is insertion-ordered, so a durability watermark makes
// the per-mutation flush O(delta) instead of re-walking every object the
// store has ever held. Returns the sink length the caller records as the
// new watermark ONCE the segment lands durably (advance-after-flush keeps
// the self-healing property: a failed flush re-stages the same tail).
pub fn persist_objects_from(mut b ObjectBackend, sink ObjectSink, from int) !int {
	// cx-platform-store#11: the sink keeps its objects in insertion order, so the tail past
	// `from` is read directly (walking all of them a flush made a load of N records O(N^2)).
	n := sink.len()
	// cx-platform-store#17: the sink's name IS object_name(payload) (ObjectSink.put),
	// so a pack backend stages under it instead of hashing every payload again.
	if mut b is PackObjectBackend {
		if !b.keyed {
			// cx-private#2037 P21X: the appenders' off-lock answers
			// published so far are this stage's (CX_2037_OLPROBE)
			b.olp_take_answers()
			defer {
				b.olp_drop_answers()
			}
			// the hex name only for the off-lock probe's answers (keyed by it); the stage is
			// keyed by the name's bytes (cx-platform-store#174)
			probe := b.olp_take.len > 0
			// https://github.com/cx-home/cx-platform-store/issues/174: a bulk stage on the
			// active log is appended a part at a time (stage_part_flush): the stage, its
			// index, the flush's record headers, offsets and cuts stay the size of a part,
			// in buffers the backend keeps, not the size of the whole build
			parted := !probe && n - from > pack_stage_part && b.stage_part_ok()
			b.pending_reserve(if parted { pack_stage_part } else { n - from })
			// a staged name is a view of the sink's run of names, not a copy (the sink
			// only appends to that run; a grown run leaves the views on the old one,
			// which they keep alive; the log's index copies the name it keeps)
			names := sink.names[32 * from..]
			for i in from .. n {
				hx := if probe { sink.hex_at(i) } else { '' }
				k := 32 * (i - from)
				b.put_digest(names[k..k + 32], hx, sink.payload_at(i))!
				if parted && b.pending.len >= pack_stage_part {
					b.stage_part_flush()!
				}
			}
			return n
		}
	}
	for i in from .. n {
		b.put_object(sink.payload_at(i))!
	}
	return n
}

// ── ObjectSink as an in-memory ObjectBackend ──────────────────────────────────
// (so the in-process graph is just the in-memory backend; uniform with the rest.)

pub fn (s &ObjectSink) has_object(hash []u8) bool {
	return s.has(hash)
}

pub fn (s &ObjectSink) get_object(hash []u8) ?[]u8 {
	return s.get(hash)
}

pub fn (mut s ObjectSink) put_object(payload []u8) ![]u8 {
	return s.put(payload)
}

pub fn (s &ObjectSink) object_count() int {
	return s.len()
}

// ── DirObjectBackend — object-per-key on the local filesystem ─────────────────
//
// The reference object-per-key backend: each object is one file named by its hex
// hash, sharded by the first two hex chars (git-style) to keep directories small.
// Structurally identical to an S3/daemon backend (PUT key=hash, GET key=hash), so
// it proves the seam offline and is the template those remote backends mirror.

pub struct DirObjectBackend {
mut:
	dir string
}

// open_dir_object_backend opens (creating if absent) an object-per-key store.
pub fn open_dir_object_backend(dir string) !DirObjectBackend {
	os.mkdir_all(dir)!
	return DirObjectBackend{
		dir: dir
	}
}

fn (b &DirObjectBackend) obj_path(hash []u8) string {
	hx := hash.hex()
	return os.join_path(b.dir, hx[..2], hx)
}

pub fn (b &DirObjectBackend) has_object(hash []u8) bool {
	return os.exists(b.obj_path(hash))
}

// get_object reads an object and self-verifies it against its content address — a
// corrupted/substituted object on the substrate is rejected (none), never handed
// back as if valid (mirrors PackReader.entry_payload's self-verification).
pub fn (b &DirObjectBackend) get_object(hash []u8) ?[]u8 {
	p := b.obj_path(hash)
	if !os.exists(p) {
		return none
	}
	data := os.read_bytes(p) or { return none }
	if compare_bytes(object_name(data), hash) != 0 {
		return none
	}
	return data
}

pub fn (mut b DirObjectBackend) put_object(payload []u8) ![]u8 {
	h := object_name(payload)
	p := b.obj_path(h)
	if os.exists(p) {
		return h // content-addressed dedup: identical object already stored
	}
	os.mkdir_all(os.dir(p))!
	os.write_file_array(p, payload)!
	return h
}

// object_count is the number of distinct objects physically stored.
pub fn (b &DirObjectBackend) object_count() int {
	mut n := 0
	shards := os.ls(b.dir) or { return 0 }
	for sh in shards {
		sub := os.join_path(b.dir, sh)
		if !os.is_dir(sub) {
			continue
		}
		entries := os.ls(sub) or { continue }
		n += entries.len
	}
	return n
}
