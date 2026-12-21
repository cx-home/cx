@[has_globals]
module cxstore

import os
import crypto.rand
import sync.stdatomic
import time

// objectstore_pack_active.v — the ACTIVE LOG of a pack backend
// (cx-platform-store#11).
//
// Before it, every flush wrote its delta as a fresh segment pack: a create, a
// write, an fsync and a rename per mutation, so a loader doing put-doc,
// set-alias and a journal append per record left three packs per record. The
// size-tiered fold then had to merge them back, file by file, and once the
// writer outran the fold worker the segment count grew without bound and every
// flush paid for it — 10 000 records left 18 397 files and the load rate fell
// with N.
//
// With the active log a flush APPENDS its delta to one log file and fsyncs it:
// durable at the same point as before (the receipt still implies the bytes are
// on media), with no file created. The log's objects are held in memory as well
// (bounded: the log is sealed at `active_seal` objects or pack_active_seal_bytes
// bytes), and are answered from there. Sealing writes them as ONE ordinary
// segment pack — the format, the fold and the compaction are unchanged — and
// then resets the log. So segments are written once per thousands of objects,
// not once per mutation, and the fold has thousands of times less to merge.
//
// Crash safety. A record is [u32 key-len][u32 blob-len][key][blob][u32 crc32 of
// everything before it in the record], big-endian, after an 8-byte magic. Open
// replays the longest valid prefix and cuts a torn tail (a crash mid-append
// leaves the records before it, all of which were fsynced, and loses only the
// mutation that never returned). A record that fails its check with whole
// records after it is not a tail but damage to committed records: the open
// refuses, naming the log and the offset, and cuts nothing
// (cx-platform-store#177) — unless the bad span holds a whole zero block
// aligned at 4,096 (a power loss inside one flush's write), or zeros from the bad
// record's start to its block's end (cx-platform-store#214): then it is cut as
// a torn tail, its bytes kept in a sibling file `<log>.cut-<gen>-<offset>`
// and named on stderr. A crash between a seal's segment rename and
// the log's reset leaves each sealed object in both places — content
// addressing dedups it at replay, as it does a crash-interrupted fold pair.
//
// The log is a store-level policy: open_pack_object_backend leaves it off
// (active_seal = 0, every flush a segment — the shape the backend's own tests
// pin), and the store turns it on for the cxpack substrate.

const pack_active_name = '.cxpack-active'
const pack_active_magic = 'CXPKLOG1'

// The v2 log (cx-platform-store#17) is the store's WRITE-AHEAD LOG: its header
// is the magic plus an 8-byte generation (random, new at every reset), and a
// record whose key is EMPTY is not an object but the refs-layer records of one
// flush (manifest lines, as text). A flush is then ONE append and ONE fsync —
// its objects and the records that name them — where it was an fsync of the
// log and then an fsync of the manifest, two flushes of the device per put.
// The manifest receives the refs when the log seals (appended, with a
// `W <gen> <n>` line saying the first n refs records of log <gen> are in it),
// and a checkpoint that rewrites the manifest writes the same line, so a
// reopen applies exactly the log's refs records the manifest lacks. A v1 log
// (objects only) still opens; a binary that knows only v1 refuses a v2 log by
// its magic instead of losing its refs.
const pack_active_magic2 = 'CXPKLOG2'
const pack_active_hdr2 = 16

// The v3 log (cx-private#784; store.md §10.1, "Digests are stored as 32
// bytes"): a v2 log whose refs records hold their lines in the packed byte
// form (digest_pack.v) — a refs line names a document by its address and its
// root, an alias by its name digest, as 64 hex digits each. Object records are
// as in v2. A v2 log still opens; the refs records appended to it stay text
// until the next reset writes a v3 log. A binary that knows only v2 refuses a
// v3 log by its magic.
const pack_active_magic3 = 'CXPKLOG3'

// The v4 log (cx-platform-store#25; store.md §10.1, "The active log carries
// the lineage acts"): a v3 log that may also hold LINEAGE records — a record
// whose key is the single byte `L` holds one flush's refs lines AND its lineage
// act records (the store's sidecar form): a u32 length, the refs lines packed
// in that many bytes, then the acts packed. One record, one CRC: a torn tail
// loses a commit's refs and its acts together, never one without the other.
// The acts ride the same append and the same device flush as the objects and
// refs they describe, and reach the sidecar when the log seals. A v3 log still opens and
// takes no lineage record; a binary that knows only v3 refuses a v4 log by its
// magic.
const pack_active_magic4 = 'CXPKLOG4'
const pack_active_lin_key = u8(`L`)

// The v5 log (cx-platform-store#151, RULING (OPERATOR) LOG-151 (a) item 3):
// a v4 log whose lineage records are COMPACT (pack_compact_*, next commit).
const pack_active_magic5 = 'CXPKLOG5'

// The v6 log (cx-platform-store#151, design-store151a change 2, piece P3): a v5
// log that may also hold the journal's RUN records — a record whose key is the
// single byte `J` holds one run of one stream, one frame a journal entry
// (vcx/store/journal_run.v is its body's codec): one record, one CRC, so a torn
// tail drops a commit's run whole. A v5 log still opens and takes no run record
// until the next reset writes a v6 log; a binary that knows only v5 refuses a v6
// log by its magic. A fresh log is v6 only on a backend whose runs are on.
const pack_active_magic6 = 'CXPKLOG6'
const pack_active_run_key = u8(`J`)

// pack_active_seal_bytes — seal the log once it holds this many payload bytes,
// whatever its object count (bounds the memory the log's objects take).
pub const pack_active_seal_bytes = 8 * 1024 * 1024

// pack_active_seal_objects — the store's default seal point, in objects.
// cx-platform-store#17: 16384, not 4096. A small put-doc is ~3 objects of
// ~70 bytes, so the object count — not the 8 MiB byte bound — sealed the log
// every ~1,365 puts, and each seal is a segment the size-tiered fold rewrites
// O(log segments) times: 60,000 single-writer puts retired 64 G instructions
// at 4096 and 53-57 G at 16384 (-13 %), with the same peak footprint (the
// byte bound still caps the log's memory).
pub const pack_active_seal_objects = 16384

// ActiveLoc — where an object's payload sits in the active log file.
struct ActiveLoc {
	off i64
	len int
}

// LogIndex — a log's objects as the backend finds them (cx-platform-store#17):
// every key's bytes in key chunks of 64 KiB, each object's entry (its place in
// the log file and where its key sits) in entry chunks of 1,024, and an
// open-addressed table of their indices, with no allocation of its own per
// object. It replaced a key array per object, a hex string of the key and a
// map slot for it (~200 bytes of collector heap an object in three
// allocations: 3.3 MB for a full 16,384-object log and as much again for the
// log sealing beside it, the largest steady share of the live set of sixteen
// writers on one store, which the collector's goal then doubles); now ~60.
// Chunks, not one buffer of each kind grown by doubling: a doubled buffer is
// up to half empty right after it grows and leaves the old one behind as
// garbage (a flat index measured 118 B an object at 16,896 objects, just past
// a doubling), where a chunk is at most one chunk short and never moves.
// Append-only between resets: a key view (key) stays valid for the index's
// life, because a key chunk is never reallocated (a key that does not fit the
// last chunk starts a new one).
pub struct LogIndex {
mut:
	kchunks [][]u8    // key bytes; each chunk made with its full capacity, never grown past it
	echunks [][]LiEnt // entry i is echunks[i / li_echunk][i % li_echunk]
	n       int
	slots   []u32 // 0 empty, else index + 1; a power of two in length, at most half full
	// https://github.com/cx-home/cx-platform-store/issues/212 P2 (log_index_hash_212.v): the
	// form, chosen at the first add, and a hash-mode index's columns (no key bytes: 17 B an
	// object, the table beside it)
	mode    u8
	hchunks [][]u64 // key hash
	pchunks [][]u64 // payload place: offset << 24 | length (li_wide_mark: in wide)
	wide    []LiWide
	klens   [][]u8 // key length (255: in klong)
	klong   []LiLong
}

// LiEnt — one object of a LogIndex: its place in the log and its key's place in the key
// chunks (the chunk, then 16 bits of offset in it: a key's head lies in a chunk's first
// 64 KiB). The key's length is written before it (li_put_key). 16 bytes where the chunk,
// offset and length took three words of their own, 32 with the padding
// (https://github.com/cx-home/cx-platform-store/issues/212); 65,536 chunks are 4 GiB of keys.
struct LiEnt {
	off  i64
	len  int
	kpos u32
}

// li_long — a key's length byte that says its length follows in 4 bytes (a key of 255 bytes
// or more; a content address is 32 or 34)
const li_long = u8(0xff)

// li_key_room — the bytes key `n` long takes in its chunk
@[inline]
fn li_key_room(n int) int {
	return if n < int(li_long) { n + 1 } else { n + 5 }
}

const li_echunk = 1024
const li_kchunk = 64 * 1024
const li_kchunk_first = 4 * 1024

// len — the objects the index holds.
@[inline]
pub fn (x &LogIndex) len() int {
	return x.n
}

@[inline]
fn (x &LogIndex) ent(i int) LiEnt {
	return x.echunks[i / li_echunk][i % li_echunk]
}

// key — object i's key, a view of the index's key chunk.
@[inline]
fn (x &LogIndex) key(i int) []u8 {
	if x.mode == li_mode_hash {
		panic('cxstore: a hash-mode log index keeps no keys (li_keys)')
	}
	kpos := x.ent(i).kpos
	p, n := x.key_at(kpos)
	at := int(kpos & 0xffff) + p
	return x.kchunks[int(kpos >> 16)][at..at + n]
}

// key_at — how far past `kpos` the key's bytes begin (its length's bytes), and its length
@[inline]
fn (x &LogIndex) key_at(kpos u32) (int, int) {
	h := unsafe { &u8(x.kchunks[int(kpos >> 16)].data) + int(kpos & 0xffff) }
	n := unsafe { h[0] }
	if n != li_long {
		return 1, int(n)
	}
	return 5, unsafe { int(u32(h[1]) << 24 | u32(h[2]) << 16 | u32(h[3]) << 8 | u32(h[4])) }
}

// loc — object i's place in the log.
@[inline]
fn (x &LogIndex) loc(i int) ActiveLoc {
	if x.mode == li_mode_hash {
		return x.li_loc(i)
	}
	e := x.ent(i)
	return ActiveLoc{
		off: e.off
		len: e.len
	}
}

// log_index_hash — FNV-1a over the key's bytes (a content address is uniform
// already; any key a keyed store gives is hashed whole all the same).
@[inline]
fn log_index_hash(k []u8) u64 {
	mut h := u64(0xcbf29ce484222325)
	for c in k {
		h = (h ^ u64(c)) * u64(0x100000001b3)
	}
	return h
}

// find — the index of the object under `key`, or none.
fn (x &LogIndex) find(key []u8) ?int {
	if x.mode == li_mode_hash {
		panic('cxstore: a hash-mode log index is asked with find_in')
	}
	if x.slots.len == 0 {
		return none
	}
	mask := u64(x.slots.len - 1)
	mut s := log_index_hash(key) & mask
	for {
		v := x.slots[int(s)]
		if v == 0 {
			return none
		}
		i := int(v) - 1
		kpos := x.ent(i).kpos
		p, n := x.key_at(kpos)
		if n == key.len
			&& unsafe { vmemcmp(&u8(x.kchunks[int(kpos >> 16)].data) + int(kpos & 0xffff) + p, key.data, isize(key.len)) } == 0 {
			return i
		}
		s = (s + 1) & mask
	}
	return none
}

// has — the index holds an object under `key`.
@[inline]
fn (x &LogIndex) has(key []u8) bool {
	if _ := x.find(key) {
		return true
	}
	return false
}

// add — object `key` at `loc`, unless the index holds it already (answers
// whether it was added).
fn (mut x LogIndex) add(key []u8, loc ActiveLoc) bool {
	if x.mode == 0 {
		x.mode = li_mode_keys
	}
	if x.mode == li_mode_hash {
		panic('cxstore: a hash-mode log index takes its objects with add_in')
	}
	if key.len == 0 || x.has(key) {
		return false
	}
	if 2 * (x.n + 1) > x.slots.len {
		x.grow()
	}
	// the key's bytes: the last key chunk if they fit, else a new chunk (a key
	// longer than a chunk gets a chunk of its own length). The first two chunks are
	// 4 and 16 KiB (https://github.com/cx-home/v/issues/125 S2: a reopened log of a few
	// dozen objects made a 64 KiB chunk, a fresh carve on the reopen's peak)
	room := li_key_room(key.len)
	if x.kchunks.len == 0
		|| x.kchunks[x.kchunks.len - 1].len + room > x.kchunks[x.kchunks.len - 1].cap {
		step := if x.kchunks.len >= 2 { li_kchunk } else { li_kchunk_first << (2 * x.kchunks.len) }
		c := if room > step { room } else { step }
		x.kchunks << []u8{cap: c}
	}
	kc := x.kchunks.len - 1
	ko := x.kchunks[kc].len
	if key.len < int(li_long) {
		x.kchunks[kc] << u8(key.len)
	} else {
		x.kchunks[kc] << li_long
		pack_active_put_u32(mut x.kchunks[kc], u32(key.len))
	}
	x.kchunks[kc] << key
	if x.n % li_echunk == 0 {
		x.echunks << []LiEnt{cap: li_echunk}
	}
	x.echunks[x.echunks.len - 1] << LiEnt{
		off:  loc.off
		len:  loc.len
		kpos: u32(kc) << 16 | u32(ko)
	}
	x.n++
	x.slot_in(x.n - 1, key)
	return true
}

fn (mut x LogIndex) slot_in(i int, key []u8) {
	mask := u64(x.slots.len - 1)
	mut s := log_index_hash(key) & mask
	for x.slots[int(s)] != 0 {
		s = (s + 1) & mask
	}
	x.slots[int(s)] = u32(i + 1)
}

// grow — a table twice the size (at least 1,024 slots), every index re-slotted.
fn (mut x LogIndex) grow() {
	n := if x.slots.len == 0 { 1024 } else { 2 * x.slots.len }
	x.slots = []u32{len: n}
	if x.mode == li_mode_hash {
		// rule 2: from the stored hashes, no key read
		for i in 0 .. x.n {
			x.li_slot(i, x.li_hash(i))
		}
		return
	}
	for i in 0 .. x.n {
		x.slot_in(i, x.key(i))
	}
}

// hex_keys — every key, as hex (the whole-store walks: object_count, the
// durable key list).
fn (x &LogIndex) hex_keys(src LiSrc) ![]string {
	keys := x.li_keys(src)!
	mut out := []string{cap: keys.len}
	for k in keys {
		out << k.hex()
	}
	return out
}

// pack_active_reserve — the bytes of blocks the active log keeps owned past
// its end (cx-platform-store#17): a commit's append lands in blocks the log
// already owns, so its F_BARRIERFSYNC / F_FULLFSYNC makes no allocation
// durable. One F_PREALLOCATE per 2 MiB of appends; the file's size, and so
// the log's format and its torn-tail cut, are unchanged. macOS only (elsewhere
// a no-op).
pub const pack_active_reserve = i64(2 * 1024 * 1024)

// set_log_reserve sets the active log's reservation in bytes (0: none, the
// append allocates as it writes — A/B rows and tests)
pub fn (mut b PackObjectBackend) set_log_reserve(n i64) {
	b.active_log.reserve = n
}

// set_active_seal turns the active log on (n > 0: seal at n objects) or off
// (n == 0: every flush writes a segment pack). Called once, at open.
pub fn (mut b PackObjectBackend) set_active_seal(n int) {
	b.active_seal = if n < 0 { 0 } else { n }
}

// active_log_stats — the active log's held descriptor: (opens, syncs, fd);
// the store's tests read it (cx-platform-store#17).
pub fn (b &PackObjectBackend) active_log_stats() (u64, u64, int) {
	return b.active_log.opens, b.active_log.syncs, b.active_log.fd_now()
}

// active_count — objects held by the active log (durable, not yet in a pack).
pub fn (b &PackObjectBackend) active_count() int {
	return b.active.len()
}

// has_active_log — does the store's directory hold a log with records? An
// open that finds no pack but a log is a store whose objects are all in it.
pub fn (b &PackObjectBackend) has_active_log() bool {
	p := os.join_path(b.dir, pack_active_name)
	return os.exists(p) && os.file_size(p) > u64(pack_active_hdr2)
}

// active_on — the log is in use (a flush appends to it).
pub fn (b &PackObjectBackend) active_on() bool {
	return b.active_seal > 0
}

// seal_is_due — the log is full and carries refs the manifest lacks: the store
// persists them (active_refs_state, then seal_persisted_refs).
pub fn (b &PackObjectBackend) seal_is_due() bool {
	return b.seal_due
}

// due_after_runs — the log is due to rotate now (seal_is_due), or the staged run records'
// write (the next flush_with_refs_lin of a commit that staged only them) brings it due: the
// bound active_publish reads after that write. https://github.com/cx-home/cx-platform-store/issues/213
// piece B: such a commit goes through the group commit, whose leader makes the rotation's
// flush outside the append's hold.
pub fn (b &PackObjectBackend) due_after_runs() bool {
	return b.due_after_with(0, 0)
}

// due_after_with — due_after_runs with `objs` more objects of `bytes` in all written beside the
// staged run records (a finished background seal's blobs, staged at that commit's flush)
pub fn (b &PackObjectBackend) due_after_with(objs int, bytes i64) bool {
	if b.seal_due {
		return true
	}
	if b.part_through || b.active_seal <= 0 {
		return false
	}
	mut n := i64(b.active_bytes) + bytes
	for r in b.run_pending {
		n += r.len
	}
	return b.active.len() + objs >= b.active_seal || n >= i64(pack_active_seal_bytes)
}

// active_refs_state — the refs records the manifest lacks (joined, in order),
// the log's generation, and the count of refs records the log holds in all.
pub fn (b &PackObjectBackend) active_refs_state() (string, u64, int) {
	return b.active_refs.join(''), b.active_gen, b.active_refs_base + b.active_refs.len
}

// active_refs_gen_n — active_refs_state's generation and count without its
// text: a caller that reads only those two (a checkpoint's freeze and
// adoption) joined every refs record of the log into a string it dropped
// (cx-private#2037 P23X: ~140 KB a W1 checkpoint)
pub fn (b &PackObjectBackend) active_refs_gen_n() (u64, int) {
	return b.active_gen, b.active_refs_base + b.active_refs.len
}

// active_lin_gen_n — active_lin_state's generation and count, likewise
pub fn (b &PackObjectBackend) active_lin_gen_n() (u64, int) {
	return b.active_gen, b.active_lin_base + b.active_lin.len
}

// active_refs_replayed — the refs records the log held at open, in order,
// and its generation; the store's replay applies the ones the manifest lacks.
pub fn (b &PackObjectBackend) active_refs_replayed() ([]string, u64) {
	return b.active_refs.clone(), b.active_gen
}

// lin_ok — the log takes lineage records (a CXPKLOG4 log, or none yet: the
// first flush creates one).
pub fn (b &PackObjectBackend) lin_ok() bool {
	return !b.active_lin_off
}

// active_lin_state — the lineage records the sidecar lacks (joined, in order),
// the log's generation, and the count of lineage records the log holds in all.
pub fn (b &PackObjectBackend) active_lin_state() (string, u64, int) {
	return b.active_lin.join(''), b.active_gen, b.active_lin_base + b.active_lin.len
}

// lin_persisted_upto records that the sidecar now holds the first n lineage
// records of this log (a seal appended them, or a sidecar rewrite holds them).
pub fn (mut b PackObjectBackend) lin_persisted_upto(n int) {
	b.leadio_settle() or {}
	total := b.active_lin_base + b.active_lin.len
	k := if n > total { total } else { n }
	drop := k - b.active_lin_base
	if drop > 0 {
		b.active_lin = b.active_lin[drop..].clone()
		b.active_lin_base = k
		b.rec_arena_trim() // P22X W1: the dropped records' bytes are let go
	}
}

// refs_persisted_upto records that the manifest now holds the first n refs
// records of this log (a checkpoint wrote the state they build, or the
// reopen found its `W` line).
pub fn (mut b PackObjectBackend) refs_persisted_upto(n int) {
	b.leadio_settle() or {}
	total := b.active_refs_base + b.active_refs.len
	k := if n > total { total } else { n }
	drop := k - b.active_refs_base
	if drop > 0 {
		b.active_refs = b.active_refs[drop..].clone()
		b.active_refs_base = k
		b.rec_arena_trim() // P22X W1: the dropped records' bytes are let go
	}
}

// seal_persisted_refs seals the log once the store has appended its refs to
// the manifest.
pub fn (mut b PackObjectBackend) seal_persisted_refs() ! {
	b.leadio_settle()!
	b.active_refs_base += b.active_refs.len
	b.active_refs = []string{}
	b.active_lin_base += b.active_lin.len
	b.active_lin = []string{}
	b.rec_arena.free_all() // P22X step 3: no record of it is kept any more
	b.seal_due = false
	b.active_write_segment()!
	b.active_reset()!
}

// flush_with_refs is a flush through the log that also carries `refs` (the
// flush's manifest lines; '' for none): the objects staged since the last
// flush and the refs land in ONE append and ONE fsync.
pub fn (mut b PackObjectBackend) flush_with_refs(refs string) ! {
	return b.flush_with_refs_lin(refs, '')
}

// flush_with_refs_lin is flush_with_refs that also carries `lin` (the flush's
// lineage act records; '' for none) in the same append (cx-platform-store#25).
// A log that takes no lineage record (lin_ok false) refuses a non-empty `lin`.
pub fn (mut b PackObjectBackend) flush_with_refs_lin(refs string, lin string) ! {
	if b.active_seal <= 0 {
		return error('cxstore: flush_with_refs needs the active log (set_active_seal)')
	}
	if lin != '' && b.active_lin_off {
		return error('cxstore: the active log is not a ${pack_active_magic4} log and takes no lineage record')
	}
	// cx-platform-store#151 P3: a commit's staged run records are a write too
	// (a laned commit's only one)
	if b.pending.len == 0 && refs == '' && lin == '' && b.run_pending.len == 0 {
		return
	}
	if g_pack_fail_write != 0 {
		g_pack_fail_write = 0
		return error('injected log write failure (test seam)')
	}
	b.stamp_legacy_hash_slots()!
	if !b.active_log.is_open_on(b.flush_active_path()) {
		os.mkdir_all(b.dir)!
	}
	b.active_flush_rl(refs, lin)!
}

// held_give_back — cx-platform-store#154 (a): the file at `fd` gives back the
// blocks it owns past its end (the active log's F_PREALLOCATE reservation,
// pack_active_reserve: up to 2 MiB). On APFS a reservation outlives the
// descriptor, so a closed 12,000-record store kept 3,840 KB on disk for its
// 2,140 KB log (store judge 12-09, 09:30 ET). On APFS an ftruncate to the
// file's own size is a no-op that keeps the reservation (probe 12-09: du
// 2,498,560 B for a 400,000 B file before and after); one byte longer, then
// back to its size, frees it (du 401,408 B). No byte of the log moves; a crash
// between the two calls leaves one zero byte past the last record, the torn
// tail the log's open already cuts. Format and torn-tail cut are unchanged.
// Answers the bytes given back (0: none owed, or no such call / it failed —
// a closed store then keeps its reservation, as before).
fn held_give_back(fd int) i64 {
	$if macos {
		mut st := C.stat{}
		if unsafe { C.fstat(fd, &st) } != 0 {
			return 0
		}
		size := i64(st.st_size)
		owned := i64(st.st_blocks) * 512
		// a file's last block is owned whole: only what lies past it is owed
		blk := if i64(st.st_blksize) > 0 { i64(st.st_blksize) } else { i64(4096) }
		if owned <= ((size + blk - 1) / blk) * blk {
			return 0
		}
		if C.ftruncate(i32(fd), u64(size + 1)) != 0 {
			return 0
		}
		if C.ftruncate(i32(fd), u64(size)) != 0 {
			return 0
		}
		mut after := C.stat{}
		if unsafe { C.fstat(fd, &after) } != 0 {
			return 0
		}
		return owned - i64(after.st_blocks) * 512
	} $else {
		return 0
	}
}

// active_log_give_back — the active log's reservation past its end is given
// back (cx-platform-store#154 (a)): the store's last handle closing (release).
// Only through the descriptor this backend holds as the log's writer: a
// handle that never appended (a read-only open, say) never cuts a file
// another process may be appending to. A later append reserves again
// (HeldAppend.append), so a reopened store's commits still land in owned
// blocks. Answers the bytes given back.
pub fn (mut b PackObjectBackend) active_log_give_back() i64 {
	b.leadio_settle() or {}
	b.active_log.zeros_off()
	fd := b.active_log.fd_now()
	if fd < 0 || !b.active_log.is_open_on(b.active_path()) {
		return 0
	}
	return held_give_back(fd)
}

// active_log_give_back_writer — cx-platform-store#154 P19c: the store's last
// handle, holding the root's writable-open guard, closes: the log's reservation
// past its end goes back even when this open never appended (no held writer
// descriptor: a reopened store's log keeps the reservation its creator made).
// The guard makes this process the log's only writer, so the file is opened for
// the two truncates and closed. Answers the bytes given back.
pub fn (mut b PackObjectBackend) active_log_give_back_writer() i64 {
	b.leadio_settle() or {}
	path := b.active_path()
	if b.active_log.is_open_on(path) {
		b.active_log.zeros_off()
		return held_give_back(b.active_log.fd_now())
	}
	if !os.exists(path) {
		return 0
	}
	mut f := os.open_file(path, 'r+') or { return 0 }
	n := held_give_back(f.fd)
	f.close()
	return n
}

fn (b &PackObjectBackend) active_path() string {
	return os.join_path(b.dir, pack_active_name)
}

// active_src — where the active log's index reads its keys (cx-platform-store#212 P2): the
// log's held descriptor when it is live, else its path (joined only by a read)
@[inline]
fn (b &PackObjectBackend) active_src() LiSrc {
	if b.active.mode != li_mode_hash {
		return LiSrc{}
	}
	if fd := b.active_log.read_fd_in(b.dir, pack_active_name) {
		return LiSrc{
			fd:   fd
			dir:  b.dir
			name: pack_active_name
		}
	}
	return LiSrc{
		dir:  b.dir
		name: pack_active_name
	}
}

// active_has — the active log holds an object under `key`
@[inline]
fn (b &PackObjectBackend) active_has(key []u8) bool {
	if b.active.mode != li_mode_hash {
		return b.active.has(key)
	}
	if b.active.n == 0 {
		return false
	}
	return b.active.has_in(key, b.active_src())
}

// active_read_hashed — a hash-mode log's object under `key` read through `fd` into `buf`: its
// key and payload in ONE read, the key confirmed against `key` (rule 1), the payload moved to
// the buffer's start. none: no record of the log holds it; false: the read failed.
fn (b &PackObjectBackend) active_read_hashed(key []u8, fd int, mut buf []u8, slack bool) ?bool {
	x := &b.active
	if x.slots.len == 0 || key.len == 0 {
		return none
	}
	if li_fail_reads() {
		return false
	}
	h := li_key_hash(key)
	mut s := LiProbe{
		s: h & u64(x.slots.len - 1)
	}
	for {
		mut i := -1
		if c := x.li_cand(h, key.len, mut s) {
			i = c
		} else {
			break
		}
		l := x.loc(i)
		n := key.len + l.len
		if buf.cap < n {
			buf = []u8{cap: if slack { n + n / 2 } else { n }}
		}
		unsafe {
			buf.len = n
		}
		unsafe { stdatomic.add_u64(&li_hash_g.reads, 1) }
		if !active_log_pread_held_fd(fd, l.off - i64(key.len), mut buf) {
			return false
		}
		if unsafe { vmemcmp(buf.data, key.data, isize(key.len)) } == 0 {
			unsafe {
				vmemmove(buf.data, &u8(buf.data) + key.len, l.len)
				buf.len = l.len
			}
			return true
		}
	}
	return none
}

// active_read_fresh — a hash-mode log's object under `key` read through `fd` into a buffer of
// its payload's size (store_doc_alloc_174: a getter read allocates its payload): key and
// payload in one read into the stack when they fit 4 KiB, else the key (stack) and the payload
// apart. none: not held, or a read failed.
fn (b &PackObjectBackend) active_read_fresh(key []u8, fd int) ?[]u8 {
	x := &b.active
	if x.slots.len == 0 || key.len == 0 || li_fail_reads() {
		return none
	}
	h := li_key_hash(key)
	mut s := LiProbe{
		s: h & u64(x.slots.len - 1)
	}
	for {
		mut i := -1
		if c := x.li_cand(h, key.len, mut s) {
			i = c
		} else {
			break
		}
		l := x.loc(i)
		n := key.len + l.len
		unsafe { stdatomic.add_u64(&li_hash_g.reads, 1) }
		if n <= 4096 {
			mut st := [4096]u8{}
			if !active_log_pread_raw(fd, &st[0], n, l.off - i64(key.len)) {
				return none
			}
			if unsafe { vmemcmp(&st[0], key.data, isize(key.len)) } != 0 {
				continue
			}
			mut out := []u8{len: l.len}
			if l.len > 0 {
				unsafe { vmemcpy(out.data, &st[key.len], l.len) }
			}
			return out
		}
		if key.len > 64 {
			if LiSrc{
				fd: fd
			}.key_cmp(l.off - i64(key.len), key) != li_same {
				continue
			}
		} else {
			mut st := [64]u8{}
			if !active_log_pread_raw(fd, &st[0], key.len, l.off - i64(key.len)) {
				return none
			}
			if unsafe { vmemcmp(&st[0], key.data, isize(key.len)) } != 0 {
				continue
			}
		}
		mut out := []u8{len: l.len}
		if !active_log_pread_raw(fd, out.data, l.len, l.off) {
			return none
		}
		return out
	}
	return none
}

// active_get_hashed is active_get of a hash-mode log
fn (b &PackObjectBackend) active_get_hashed(key []u8) ?[]u8 {
	if fd := b.active_log.read_fd_in(b.dir, pack_active_name) {
		if d := b.active_read_fresh(key, fd) {
			return d
		}
	}
	path := b.active_path()
	i := b.active.find_in(key, LiSrc{ path: path }) or { return none }
	l := b.active.loc(i)
	if fd := b.active_log.read_fd_on(path) {
		if d := active_log_pread_fd(fd, l.off, l.len) {
			return d
		}
	}
	return active_log_pread(path, l.off, l.len)
}

// active_get_held_hashed is active_get_held of a hash-mode log
fn (b &PackObjectBackend) active_get_held_hashed(key []u8, mut held []u8) ?[]u8 {
	if fd := b.active_log.read_fd_in(b.dir, pack_active_name) {
		ok := b.active_read_hashed(key, fd, mut held, true) or { return none }
		if !ok {
			return none
		}
		return held
	}
	// https://github.com/cx-home/cx-platform-store/issues/207: no held descriptor (a rename
	// since the last append): the log is opened for this one read, into `held` still
	path := b.active_path()
	i := b.active.find_in(key, LiSrc{ path: path }) or { return none }
	l := b.active.loc(i)
	own := active_log_open_ro(path)
	if own < 0 {
		return none
	}
	defer {
		active_log_close(own)
	}
	if held.cap < l.len {
		held = []u8{cap: l.len + l.len / 2}
	}
	unsafe {
		held.len = l.len
	}
	if !active_log_pread_held_fd(own, l.off, mut held) {
		return none
	}
	return held
}

// pack_active_keep_buf — the largest append buffer a backend keeps for the
// next flush (flush_buf); a larger one is the flush's own
const pack_active_keep_buf = 64 * 1024

// pack_active_keep_flush — the largest flush buffer (flush_buf) a backend keeps for the
// next flush, so a flush of many small records does not allocate it again
// (https://github.com/cx-home/cx-platform-store/issues/197); a body of pack_active_cut_min
// bytes or more is never copied into it
// (https://github.com/cx-home/cx-platform-store/issues/212), and a bulk flush past it is its own
const pack_active_keep_flush = 256 * 1024

// pack_active_keep_cuts — the most cuts a kept cut list holds (a part of a bulk
// stage, pack_stage_part objects, fits; https://github.com/cx-home/cx-platform-store/issues/174)
const pack_active_keep_cuts = 1024

// pack_stage_part — the objects a part of a bulk stage holds (persist_objects_from):
// at most pack_pending_scan * 64, the stage block pending_reset keeps
const pack_stage_part = 1024

// stage_part_ok — a bulk stage may be appended a part at a time: the log is in
// use, no append of it is deferred to a group-commit leader, and no run is
// staged (a part's flush would write it before the put's own flush)
fn (b &PackObjectBackend) stage_part_ok() bool {
	return b.active_on() && !(b.leadio_on && b.defer_sync) && b.leadio == unsafe { nil }
		&& b.run_pending.len == 0
}

// stage_part_flush appends a part of a bulk stage to the log, unsynced (the put's
// own flush syncs it; a crash before that leaves objects no ref names, as a
// failed put does); the part leaves the stage as any flushed objects do
fn (mut b PackObjectBackend) stage_part_flush() ! {
	b.part_nosync = true
	defer {
		b.part_nosync = false
	}
	b.active_flush_rl('', '')!
}

// stage_through — the staged objects appended to the active log now, unsynced
// (https://github.com/cx-home/v/issues/125 V8: a journal seal's run blobs, each let go as
// it finishes instead of held to the seal's commit): the commit that names them syncs the
// log after them, and a crash before it leaves objects no ref names. Inside a group-commit
// leader's deferred flush too: an append it deferred is settled first, this one is written
// here, and the leader's sync follows both. The staged runs stay staged: they go with their
// commit, and the log's rotation is the commit's to decide (part_through: read at a blob,
// the log's bytes still count the runs the seal is about to let go, and the log was due one
// background seal early). Answers false, doing nothing, with no active log.
pub fn (mut b PackObjectBackend) stage_through() !bool {
	if !b.active_on() || b.keyed {
		return false
	}
	// what the caller's last append made due is settled before the part, with its own check
	b.leadio_settle()!
	b.part_through = true
	defer {
		b.part_through = false
	}
	e0 := b.log_end()
	b.stage_part_flush()!
	// READ (cx-platform-store#226): the bytes a seal's run blobs wrote through the log
	if b.log_end() > e0 {
		g_pack_active_through_bytes += u64(b.log_end() - e0)
	}
	return true
}

// pack_active_cut_min — the object body a flush past its kept buffer writes from where
// it lies (append_parts), not copied into the flush's buffer: a journal run seal's
// commit puts MBs of run blobs, and a rotation's seal set the append row's peak with
// the copy (https://github.com/cx-home/cx-platform-store/issues/197). Where writev gathers
// the spans (held_write_iov) the least cut body is held_iov_cut_min: the 12,000-child
// [index]'s 12,389 small bodies were copied into a 3.9 MB buffer
// (https://github.com/cx-home/cx-platform-store/issues/174)
const pack_active_cut_min = 32 * 1024

// flush_active_path — active_path, joined once per directory (a put's flush
// asked for it twice)
fn (mut b PackObjectBackend) flush_active_path() string {
	if b.flush_dir != b.dir || b.flush_path == '' {
		b.flush_path = b.active_path()
		b.flush_dir = b.dir
	}
	return b.flush_path
}

fn pack_active_put_u32(mut buf []u8, v u32) {
	buf << u8(v >> 24)
	buf << u8(v >> 16)
	buf << u8(v >> 8)
	buf << u8(v)
}

fn pack_active_get_u32(d []u8, at int) u32 {
	return (u32(d[at]) << 24) | (u32(d[at + 1]) << 16) | (u32(d[at + 2]) << 8) | u32(d[at + 3])
}

fn pack_active_record(p KeyedPayload) []u8 {
	mut rec := []u8{cap: 12 + p.key.len + p.blob.len}
	pack_active_put_record(mut rec, p)
	return rec
}

// pack_active_put_record frames one object record onto the end of `buf`
// (pack_active_record's bytes): a flush writes each record into its one
// append buffer, not into a record of its own copied after
// (cx-platform-store#60).
fn pack_active_put_record(mut buf []u8, p KeyedPayload) {
	at := buf.len
	pack_active_put_u32(mut buf, u32(p.key.len))
	pack_active_put_u32(mut buf, u32(p.blob.len))
	buf << p.key
	buf << p.blob
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// pack_active_put_record_cut — pack_active_put_record's record with its body left
// out of `buf`: a cut at its place (the append writes it there), and the crc over
// the record as written
fn pack_active_put_record_cut(mut buf []u8, p KeyedPayload, mut cuts []AppendCut) {
	at := buf.len
	pack_active_put_u32(mut buf, u32(p.key.len))
	pack_active_put_u32(mut buf, u32(p.blob.len))
	buf << p.key
	cuts << AppendCut{
		at:   buf.len
		body: p.blob
	}
	pack_active_put_u32(mut buf, crc32_ieee_more(crc32_ieee(buf[at..]), p.blob))
}

// pack_active_lin_record frames one flush's refs lines ('' for none) and its
// lineage act records as ONE record: key `L`, then a u32 length, the refs lines
// packed in that many bytes, the acts packed.
fn pack_active_lin_record(refs string, lin string) []u8 {
	rp := if refs == '' { []u8{} } else { digest_pack_form(refs.bytes()) }
	lp := digest_pack_form(lin.bytes())
	blen := 4 + rp.len + lp.len
	mut rec := []u8{cap: 13 + blen}
	pack_active_put_u32(mut rec, 1)
	pack_active_put_u32(mut rec, u32(blen))
	rec << pack_active_lin_key
	pack_active_put_u32(mut rec, u32(rp.len))
	rec << rp
	rec << lp
	pack_active_put_u32(mut rec, crc32_ieee(rec))
	return rec
}

// put_lin_record (cx-private#2037 P22X step 4, CX_2037_LEANAPP=1) frames a flush's
// refs lines and lineage acts record onto the end of `buf` — pack_active_lin_record's
// bytes, the texts read in place and packed in the backend's kept buffers (refs_pack,
// lin_pack; only the flush, under the store's op-lock, frames records), not copied,
// packed into fresh buffers and framed in a record of their own first.
fn (mut b PackObjectBackend) put_lin_record(mut buf []u8, refs string, lin string) {
	rl := unsafe { refs.str.vbytes(refs.len) }
	ll := unsafe { lin.str.vbytes(lin.len) }
	rp := if refs == '' { []u8{} } else { pack_form_kept(rl, mut b.refs_pack) }
	lp := pack_form_kept(ll, mut b.lin_pack)
	at := buf.len
	pack_active_put_u32(mut buf, 1)
	pack_active_put_u32(mut buf, u32(4 + rp.len + lp.len))
	buf << pack_active_lin_key
	pack_active_put_u32(mut buf, u32(rp.len))
	unsafe {
		buf.push_many(rp.data, rp.len)
		buf.push_many(lp.data, lp.len)
	}
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// pack_form_kept is digest_pack_form(src) packed in `keep` (its capacity reused): `keep`
// when packing shortens `src`, `src` itself when it holds no escape byte, else (rare) a
// fresh escaped copy. The answer is read before `keep` is packed into again.
fn pack_form_kept(src []u8, mut keep []u8) []u8 {
	if digest_pack_into(src, mut keep) {
		return keep
	}
	if digest_pack_escape !in src {
		return src
	}
	return digest_pack_form(src)
}

// pack_active_lin_split — a lineage record's body as (refs lines, acts).
fn pack_active_lin_split(blob []u8) !(string, string) {
	if blob.len < 4 {
		return error('a lineage record shorter than its length field')
	}
	rl := int(pack_active_get_u32(blob, 0))
	if rl < 0 || 4 + rl > blob.len {
		return error('a lineage record whose refs part overruns it')
	}
	refs := if rl == 0 { '' } else { digest_unpack(blob[4..4 + rl])!.bytestr() }
	return refs, digest_unpack(blob[4 + rl..])!.bytestr()
}

fn pack_active_refs_record(refs string, text bool) []u8 {
	mut rec := []u8{cap: 12 + refs.len}
	pack_active_put_refs_record(mut rec, refs, text)
	return rec
}

// pack_active_put_refs_record frames a refs record onto the end of `buf`
// (pack_active_refs_record's bytes); the lines are read in place, not
// copied first (cx-platform-store#60).
fn pack_active_put_refs_record(mut buf []u8, refs string, text bool) {
	lines := unsafe { refs.str.vbytes(refs.len) }
	at := buf.len
	pack_active_put_u32(mut buf, 0)
	if text {
		pack_active_put_u32(mut buf, u32(lines.len))
		buf << lines
	} else {
		body := digest_pack_form(lines)
		pack_active_put_u32(mut buf, u32(body.len))
		buf << body
	}
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// put_refs_record frames a flush's refs record onto the end of `buf` in the
// log's form (text on a v2 log, packed on a v4 one). cx-platform-store#60:
// the packed lines are built in refs_pack, a buffer the backend keeps (only
// the flush, under the store's op-lock, frames refs), not in a fresh one the
// size of the lines on every put's flush.
fn (mut b PackObjectBackend) put_refs_record(mut buf []u8, refs string) {
	if b.active_text_refs {
		pack_active_put_refs_record(mut buf, refs, true)
		return
	}
	lines := unsafe { refs.str.vbytes(refs.len) }
	at := buf.len
	pack_active_put_u32(mut buf, 0)
	if digest_pack_into(lines, mut b.refs_pack) {
		pack_active_put_u32(mut buf, u32(b.refs_pack.len))
		unsafe { buf.push_many(b.refs_pack.data, b.refs_pack.len) }
	} else if digest_pack_escape !in lines {
		// packing would not shorten it: the lines are the body
		pack_active_put_u32(mut buf, u32(lines.len))
		unsafe { buf.push_many(lines.data, lines.len) }
	} else {
		body := digest_pack_form(lines)
		pack_active_put_u32(mut buf, u32(body.len))
		buf << body
	}
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// active_flush appends everything staged to the log, fsyncs it, and moves it
// to the log's in-memory set; seals when the log is full.
fn (mut b PackObjectBackend) active_flush() ! {
	return b.active_flush_rl('', '')
}

fn (mut b PackObjectBackend) active_flush_rl(refs string, lin string) ! {
	b.active_flush_rl_do(refs, lin)!
	b.handed++
}

// handed — the flushes that handed the staged objects, refs and runs to the log (written, or
// placed for a group-commit leader to write: P24X); a failed one does not count. A refused
// journal batch whose commit failed reads it to know whether another commit wrote its records
// since (https://github.com/cx-home/cx-platform-store/issues/221)
pub fn (b &PackObjectBackend) handed() u64 {
	return b.handed
}

fn (mut b PackObjectBackend) active_flush_rl_do(refs string, lin string) ! {
	b.leadio_settle()!
	// cx-platform-store#151: the staged runs the call came for may have been a
	// deferred append's, published by the settle — nothing is left to write
	// (a part, part_nosync, takes the staged objects alone)
	nrun := if b.part_nosync { 0 } else { b.run_pending.len }
	if b.pending.len == 0 && refs == '' && lin == '' && nrun == 0 {
		return
	}
	mut need := if refs != '' { 12 + refs.len } else { 0 }
	if lin != '' {
		need += 13 + lin.len
	}
	for p in b.pending {
		need += 12 + p.key.len + p.blob.len
	}
	for i in 0 .. nrun {
		need += 13 + b.run_pending[i].len
	}
	// https://github.com/cx-home/cx-platform-store/issues/226 S4: no commit takes the log past
	// its view limit (the #223 guard: a log over it is refused at every reopen). Checked before
	// the first byte is written, so the commit fails whole (#221: a journal batch is dropped)
	// and the log is as it was; a caller's commit is refused active_log_view_reserve() earlier
	// than the store's own through-writes (a seal's run blobs), so a seal always has room.
	b.view_room_check(nrun, refs, lin)!
	// https://github.com/cx-home/cx-platform-store/issues/212: a body of pack_active_cut_min
	// bytes or more is written from where it lies at any flush, a staged run's (a journal
	// page's record) as an object's (a run seal's blob): a flush under the kept buffer's
	// bound copied it, and the kept buffer stayed as large as the largest one (207 KB after
	// a run seal of 12,000 records)
	cut_min := if need > pack_active_keep_flush { held_iov_cut_min } else { pack_active_cut_min }
	// https://github.com/cx-home/cx-platform-store/issues/197: a flush past the kept
	// buffer frames its large objects' records in it and writes their bodies from
	// the pending objects (append_parts; a deferred append's leader likewise: the
	// objects stay pending until its settle publishes them)
	mut ncut := 0
	for p in b.pending {
		if p.blob.len >= cut_min {
			need -= p.blob.len
			ncut++
		}
	}
	for i in 0 .. nrun {
		if b.run_pending[i].len >= pack_active_cut_min {
			need -= b.run_pending[i].len
			ncut++
		}
	}
	// the kept cut list, emptied by length (its bodies were let go after the last
	// append that took it); a deferred append takes it (leadio below)
	mut cuts := unsafe { b.flush_cuts }
	unsafe {
		cuts.len = 0
	}
	if cuts.cap < ncut {
		cuts = []AppendCut{cap: ncut}
	}
	mut cut := 0 // the bodies' bytes before buf's end
	// the kept buffers, emptied by length: V's clear() drops a buffer that was
	// sliced (a record's crc reads a slice of it), and the next flush would
	// allocate it again
	mut buf := unsafe { b.flush_buf }
	unsafe {
		buf.len = 0
	}
	if buf.cap < need {
		// a sixteenth more: the next page's record is rarely the same size to the byte
		buf = []u8{cap: need + need / 16}
	}
	path := b.flush_active_path()
	mut rel := unsafe { b.flush_rel } // each payload's offset in buf
	unsafe {
		rel.len = 0
	}
	for p in b.pending {
		rel << i64(buf.len + cut + 8 + p.key.len)
		if p.blob.len >= cut_min {
			pack_active_put_record_cut(mut buf, p, mut cuts)
			cut += p.blob.len
		} else {
			pack_active_put_record(mut buf, p)
		}
	}
	// cx-platform-store#151 P3: the staged runs, one `J` record each (a v6 log
	// only: run_stage brought the log to v6 before it staged one)
	mut run_rel := []i64{cap: nrun}
	for i in 0 .. nrun {
		run_rel << i64(buf.len + cut + 9)
		if b.run_pending[i].len >= pack_active_cut_min {
			pack_active_put_run_record_cut(mut buf, b.run_pending[i], mut cuts)
			cut += b.run_pending[i].len
		} else {
			pack_active_put_run_record(mut buf, b.run_pending[i])
		}
	}
	if lin != '' && !b.lin_full {
		// cx-platform-store#151 LOG-151 (3): a v5 log's lineage record is compact
		b.put_compact_record(mut buf, refs, lin)
	} else if lin != '' && rec_arena_on() {
		b.put_lin_record(mut buf, refs, lin)
	} else if lin != '' {
		buf << pack_active_lin_record(refs, lin)
	} else if refs != '' {
		b.put_refs_record(mut buf, refs)
	}
	if buf.cap <= pack_active_keep_flush {
		b.flush_buf = buf
	}
	if rel.cap <= pack_active_keep_flush / 8 {
		b.flush_rel = rel
	}
	// https://github.com/cx-home/cx-platform-store/issues/151 P6: nor the refs
	// lines and acts a bulk flush packed (a journal run seal's commit: MBs)
	if b.refs_pack.cap > pack_active_keep_buf {
		b.refs_pack = []u8{}
	}
	if b.lin_pack.cap > pack_active_keep_buf {
		b.lin_pack = []u8{}
	}
	if b.leadio_on && !b.defer_sync {
		lio_count(3, time.sys_mono_now())
	}
	if b.leadio_on && b.defer_sync && !b.part_nosync && b.active_log.append_place(path, buf.len + cut, resoff_on())! {
		// cx-private#2037 P24X: the place is taken under the op-lock; the
		// bytes are written by the group-commit leader once it lets the lock
		// go (leadio_write), and published by the next use of the log
		// (leadio_settle). Until then the objects stay staged (pending): a
		// reader finds them there, as before the flush.
		b.sync_owed = true
		b.flush_cuts = []AppendCut{}
		b.leadio = &LeadIo{
			buf:     buf
			cuts:    cuts
			rel:     rel
			fd:      b.active_log.fd_now()
			base:    b.active_log.appended_at()
			off:     b.active_log.write_off()
			map:     b.active_log.map_now()
			n:       b.pending.len
			refs:    refs
			lin:     lin
			path:    path
			reserve: b.active_log.take_owed() // P22X RESOFF (0 when off)
			nruns:   run_rel.len
			run_rel: run_rel
		}
		if b.leadio.map != unsafe { nil } {
			b.leadio.map.hold()
		}
		if run_rel.len > 0 {
			// the deferred runs' bytes are taken: no later commit extends them
			// (the lane extends a run only in the flush generation it staged it)
			b.run_flushes++
		}
		return
	}
	if b.leadio_on && b.defer_sync {
		lio_count(4, time.sys_mono_now())
	}
	// cx-platform-store#17: the log is held open across flushes and the fsync
	// is on ITS descriptor (os.open_append left File.fd = 0, so the old
	// `C.fsync(f.fd)` synced stdin). A missing log is created with its magic
	// (written, fsynced, closed) and then appended to like any other.
	if b.defer_sync {
		b.sync_owed = true
	}
	// a part of a bulk stage (stage_part_flush) is appended unsynced: the flush
	// of the put it is part of syncs the log, these records with it
	if !b.active_log.append_parts(path, buf, cuts, !b.defer_sync && !b.part_nosync) or {
		return error('cxstore: active log ${path} unwritable: ${err.msg()}')
	} {
		// a missing log is created in the form `buf`'s refs record was built for
		b.active_gen = pack_active_new_gen()
		if b.lin_full && !b.active_text_refs {
			// a v4 log's records (built in its form) go to a v4 log
			pack_active_create_v4(path, b.active_gen)!
		} else {
			// a v6 log when its runs are on, or when `buf` holds run records
			v6 := !b.active_text_refs && (b.log_v6 || b.runs_on || run_rel.len > 0)
			// cx-platform-store#151 S1: at `barrier` the header is not flushed
			// on its own: the append below flushes the same descriptor at
			// `barrier`, header and records in order; every other level keeps
			// the header's full flush
			pack_active_create_runs(path, b.active_gen, []u8{}, !b.active_text_refs,
				b.active_log.level != .barrier, 0, v6)!
			b.log_v6 = v6
		}
		b.active_log.append_parts(path, buf, cuts, true) or {
			return error('cxstore: active log ${path} unwritable: ${err.msg()}')
		}
	}
	// the cut list is kept for the next flush, its bodies let go now (a kept
	// list holding them would keep the payloads it wrote reachable)
	if cuts.cap <= pack_active_keep_cuts {
		unsafe { vmemset(cuts.data, 0, cuts.len * int(sizeof(AppendCut))) }
		b.flush_cuts = cuts
	}
	base := b.active_log.appended_at()
	// cx-platform-store#151: the runs are published first — the objects'
	// publish may find the log full and reset it, and the reset carries the
	// log's published runs into the fresh log (a run published after it would
	// name its place in the log the reset replaced)
	if run_rel.len > 0 {
		b.run_publish(base, run_rel, run_rel.len)
	}
	b.active_publish(base, rel, b.pending.len, refs, lin)!
}

// active_publish moves the first `n` staged objects into the log's set (at
// `base` + their offsets in the append), records the append's refs and
// lineage records, and seals when the log is full (the end of
// active_flush_rl; cx-private#2037 P24X: also a deferred append's, once
// written)
fn (mut b PackObjectBackend) active_publish(base i64, rel []i64, n int, refs string, lin string) ! {
	for i in 0 .. n {
		p := b.pending[i]
		if b.active.add_in(p.key, ActiveLoc{
			off: base + rel[i]
			len: p.blob.len
		}, b.active_src())
		{
			b.active_bytes += p.blob.len
		}
	}
	// cx-platform-store#60 cut 8: the log keeps the caller's text, not a copy.
	// V's `<<` of a string variable clones it (cgen needs_clone), and the
	// caller's refs (store_refs_blob) and lin (a join) are fresh text of each
	// put that no one writes again: the clone was ~280 B a put of garbage.
	if refs != '' && rec_arena_on() {
		// P22X step 3: kept in the active log's arena, outside the collector
		b.active_refs << b.rec_arena.keep(refs)
		b.active_bytes += refs.len
	} else if refs != '' {
		unsafe { b.active_refs.push_many(&refs, 1) }
		b.active_bytes += refs.len
	}
	if lin != '' && rec_arena_on() {
		b.active_lin << b.rec_arena.keep(lin)
		b.active_bytes += lin.len
	} else if lin != '' {
		unsafe { b.active_lin.push_many(&lin, 1) }
		b.active_bytes += lin.len
	}
	if n >= b.pending.len {
		b.pending_reset()
		b.pending_set_reset()
	} else {
		// objects staged after the deferred append stay staged
		b.pending = b.pending[n..].clone()
		b.pending_set_reset()
		if b.pending.len > pack_pending_scan {
			b.pending_ix_rebuild()
		}
	}
	// cx-platform-store#226: a log whose file reached its cap is due, whatever its live bytes
	if !b.part_through && (b.active.len() >= b.active_seal
		|| b.active_bytes >= pack_active_seal_bytes || b.log_file_over()) {
		// cx-platform-store#151: a log holding run records is due, as one
		// holding refs or lineage is — its runs seal into run objects first
		// (store/journal_run_seal.v), then it rotates on the store's background
		// path at its commits' level; an in-line seal would reset it and write
		// its segment at `full` and carry the unsealed runs on
		if b.active_refs.len > 0 || b.active_lin.len > 0 || b.active_runs.len > 0 {
			b.seal_due = true
		} else {
			b.active_seal_now()!
		}
	}
}

// pack_active_new_gen — a fresh log generation (64 random bits; a `W` line
// names the log it speaks for by it).
fn pack_active_new_gen() u64 {
	bs := rand.read(8) or { return (u64(os.getpid()) << 32) | u64(0x5eed) }
	mut g := u64(0)
	for x in bs {
		g = (g << 8) | u64(x)
	}
	return if g == 0 { u64(1) } else { g }
}

fn pack_active_header(gen u64, packed bool) []u8 {
	return pack_active_header_v(gen, packed, false)
}

// pack_active_header_v — a fresh log's header: v6 when `runs` (the store writes
// run records, P3), else as pack_active_header
fn pack_active_header_v(gen u64, packed bool, runs bool) []u8 {
	// cx-platform-store#151 LOG-151 (3): a fresh packed log is v5 (compact lineage records)
	mut h := if packed && runs {
		pack_active_magic6.bytes()
	} else if packed {
		pack_active_magic5.bytes()
	} else {
		pack_active_magic2.bytes()
	}
	pack_active_put_u32(mut h, u32(gen >> 32))
	pack_active_put_u32(mut h, u32(gen))
	return h
}

// pack_active_create_with writes a fresh v4 log: its header, then `records`
// (already framed, refs and lineage records packed), fsynced.
fn pack_active_create_with(path string, gen u64, records []u8) ! {
	return pack_active_create_v(path, gen, records, true)
}

// pack_active_create_v writes a fresh log, v4 when `packed`, else v2 (an
// append to a v2 log whose file went missing keeps the v2 records it built).
fn pack_active_create_v(path string, gen u64, records []u8, packed bool) ! {
	return pack_active_create_flush(path, gen, records, packed, true)
}

// pack_active_create_flush is pack_active_create_v; with `flush` false the
// header is written but not flushed (the caller flushes the file `full`
// before it acknowledges anything that depends on it).
fn pack_active_create_flush(path string, gen u64, records []u8, packed bool, flush bool) ! {
	return pack_active_create_reserved(path, gen, records, packed, flush, 0)
}

// pack_active_create_reserved is pack_active_create_flush; the file also
// owns `reserve` bytes of blocks past its header (held_reserve, before the
// flush, so the flush makes the reservation durable with the header)
fn pack_active_create_reserved(path string, gen u64, records []u8, packed bool, flush bool, reserve i64) ! {
	return pack_active_create_runs(path, gen, records, packed, flush, reserve, false)
}

// pack_active_create_runs is pack_active_create_reserved; a v6 log when `runs`
fn pack_active_create_runs(path string, gen u64, records []u8, packed bool, flush bool, reserve i64, runs bool) ! {
	mut f := os.create(path) or {
		return error('cxstore: active log ${path} uncreatable: ${err.msg()}')
	}
	mut hdr := pack_active_header_v(gen, packed, runs)
	hdr << records
	f.write(hdr) or {
		f.close()
		return error('cxstore: active log ${path} header write failed: ${err.msg()}')
	}
	f.flush()
	if reserve > 0 {
		held_reserve(f.fd, reserve)
	}
	if flush && !durable_sync(f.fd, .full) {
		f.close()
		return error('cxstore: active log ${path} header fsync failed')
	}
	f.close()
}

// active_seal_now writes the log's objects as one segment pack, then resets
// the log. The segment lands (atomic rename) before the reset, so a crash
// between the two only duplicates objects.
pub fn (mut b PackObjectBackend) active_seal_now() ! {
	b.leadio_settle()!
	if b.active.len() > 0 {
		b.active_write_segment()!
	} else if b.active_refs_base == 0 && b.active_lin_base == 0 {
		return
	}
	b.active_reset()!
}

// active_write_segment writes the log's objects as one segment pack, in log
// order, their payloads read from the log file itself (mapped where the
// platform maps: views of its pages, no heap copy).
fn (mut b PackObjectBackend) active_write_segment() ! {
	b.leadio_settle()!
	if b.active.len() == 0 {
		return
	}
	path := b.active_path()
	// https://github.com/cx-home/cx-platform-store/issues/197: the log is read through one
	// window of seal_window bytes, as seal_write reads it (cx-platform-store#194) — mapped
	// whole, its touched pages were resident at once and set the journal append row's peak
	// at each rotation. Where the platform gives no descriptor it is mapped, as before.
	fd := active_log_open_ro(path)
	if fd >= 0 {
		defer {
			active_log_close(fd)
		}
		keys := b.active.li_keys(LiSrc{ fd: fd, path: path })!
		mut w := SealLogWindow{
			fd:   fd
			path: path
			idx:  b.active
			size: i64(os.file_size(path))
			buf:  []u8{len: seal_window}
		}
		b.write_segment_src(keys, mut w)!
		return
	}
	data, ptr, mlen := active_log_map(path)!
	defer {
		active_log_unmap(ptr, mlen)
	}
	mut entries := []KeyedPayload{cap: b.active.len()}
	akeys := b.active.li_keys(li_src_mem(data, path))!
	for i in 0 .. b.active.len() {
		k := akeys[i]
		l := b.active.loc(i)
		if l.off < 0 || l.off + i64(l.len) > i64(data.len) {
			return error('cxstore: active log ${path} is shorter than its objects (offset ${l.off})')
		}
		entries << KeyedPayload{
			key:  k
			blob: data[int(l.off)..int(l.off) + l.len]
		}
	}
	b.write_segment_of(entries)!
}

// active_reset empties the log: a fresh file holding only the magic, installed
// by rename, and an empty in-memory set.
fn (mut b PackObjectBackend) active_reset() ! {
	b.leadio_settle()!
	path := b.active_path()
	// the held descriptor is on the file the rename replaces (cx-platform-store#17)
	b.active_log.close()
	b.active_log.kend = -1
	gen := pack_active_new_gen()
	// The refs records the manifest does not hold yet (a pack rewrite that is
	// not a seal — compaction past its checkpoint has none; a key rotation's
	// or a shred's pack rewrite may) are carried into the new log under its
	// new generation: no `W` line names it, so a reopen applies all of them.
	mut carried := []u8{}
	mut cbytes := 0
	for r in b.active_refs {
		carried << pack_active_refs_record(r, false)
		cbytes += r.len
	}
	// cx-platform-store#25: so are the lineage records the sidecar lacks
	for r in b.active_lin {
		carried << pack_active_compact_record('', r)
		cbytes += r.len
	}
	// cx-platform-store#151 P3: and the run records — until the seal turns them
	// into run objects (P5) the log is their only home, so they move with it,
	// in log order, read from the log the rename replaces
	mut runs := []ActiveLoc{cap: b.active_runs.len}
	for l in b.active_runs {
		body := active_log_pread(path, l.off, l.len) or {
			return error('cxstore: active log ${path}: a run record did not read for the reset')
		}
		runs << ActiveLoc{
			off: i64(pack_active_hdr2 + carried.len + 9)
			len: l.len
		}
		pack_active_put_run_record(mut carried, body)
		cbytes += l.len
	}
	v6 := b.runs_on || runs.len > 0
	if os.exists(path) || carried.len > 0 {
		// written and fsynced before the rename: a crash never leaves a log
		// with no header (an open refuses one), and before the rename the old
		// log still holds everything the new one carries.
		tmp := path + '.tmp'
		pack_active_create_runs(tmp, gen, carried, true, true, 0, v6) or {
			return error('cxstore: active log reset failed: ${err.msg()}')
		}
		os.mv(tmp, path) or {
			os.rm(tmp) or {}
			return error('cxstore: active log reset rename failed: ${err.msg()}')
		}
		held_replaced()
	}
	b.active_gen = gen
	b.active = LogIndex{}
	b.active_bytes = cbytes
	b.runs_dead = 0
	b.runs_dead_at = []int{}
	b.active_refs_base = 0
	b.active_text_refs = false
	b.active_lin_base = 0
	b.active_lin_off = false
	b.lin_full = false // the fresh log is a v5 one
	b.seal_due = false
	b.active_runs = runs
	b.run_bytes = 0
	for l in runs {
		b.run_bytes += l.len
	}
	b.log_v6 = v6
}

// set_level — the durability the active log's next appends make (W1-DUR):
// the group-commit leader sets its batch's strongest level before the flush.
pub fn (mut b PackObjectBackend) set_level(d Durability) {
	b.active_log.level = d
}

// level — the active log's current durability level.
pub fn (b &PackObjectBackend) level() Durability {
	return b.active_log.level
}

// log_flush_sig / log_dup — the active log's flush_sig and dup_now, for the
// store's background flusher (DUR-1).
pub fn (b &PackObjectBackend) log_flush_sig() string {
	return b.active_log.flush_sig()
}

pub fn (b &PackObjectBackend) log_dup() int {
	return b.active_log.dup_now()
}

// set_defer_sync — see defer_sync (#784 S0).
pub fn (mut b PackObjectBackend) set_defer_sync(on bool) {
	b.defer_sync = on
}

// take_sync_fd — when a deferred-sync flush appended to the log, a duplicate
// of the log's held descriptor for the caller to fsync (and close) outside the
// store's op-lock; -1 when nothing is owed (#784 S0). A duplicate, because the
// held descriptor may be closed or replaced under the lock meanwhile: fsync on
// the duplicate still makes the appended bytes of THAT file durable, and a log
// replaced in between was sealed into a fsynced pack first.
pub fn (mut b PackObjectBackend) take_sync_fd() int {
	if !b.sync_owed {
		return -1
	}
	b.sync_owed = false
	if b.rot_fd >= 0 {
		fd := b.rot_fd
		b.rot_fd = -1
		return fd
	}
	fd := b.active_log.fd_now()
	if fd < 0 {
		return -1
	}
	return active_log_dup(fd)
}

// SyncFd — a descriptor of the active log the group-commit leaders' device
// flushes share (cx-private#2037 P32X: a dup and a close an append were 1.6 %
// of a 1-writer append's thread): held by the backend while that log is the
// open one and by each leader whose flush is under way; the last holder to
// let go closes it.
@[heap]
pub struct SyncFd {
pub:
	fd int
mut:
	refs u64
}

// release lets go of one hold; the last one closes the descriptor
pub fn (s &SyncFd) release() {
	if C.atomic_fetch_sub_u64(voidptr(&s.refs), 1) == 1 {
		C.close(s.fd)
	}
}

// holds — the holds on the descriptor (tests)
pub fn (s &SyncFd) holds() u64 {
	return stdatomic.load_u64(&s.refs)
}

// take_sync_ref is take_sync_fd with the active log's descriptor shared: the
// leader's hold on the descriptor the backend keeps for the open log (made at
// the log's first owed flush), let go by active_log_fsync_ref; a rotation's
// descriptor of the log it sealed is the leader's alone, as before.
pub fn (mut b PackObjectBackend) take_sync_ref() &SyncFd {
	if !b.sync_owed {
		return unsafe { nil }
	}
	b.sync_owed = false
	if b.rot_fd >= 0 {
		fd := b.rot_fd
		b.rot_fd = -1
		return &SyncFd{
			fd:   fd
			refs: 1
		}
	}
	fd := b.active_log.fd_now()
	if fd < 0 {
		return unsafe { nil }
	}
	if b.sync_h != unsafe { nil } && b.sync_h_opens == b.active_log.opens
		&& b.sync_h_dev == b.active_log.dev && b.sync_h_ino == b.active_log.ino {
		C.atomic_fetch_add_u64(voidptr(&b.sync_h.refs), 1)
		return b.sync_h
	}
	b.sync_drop()
	d := active_log_dup(fd)
	if d < 0 {
		return unsafe { nil }
	}
	b.sync_h = &SyncFd{
		fd:   d
		refs: 2
	}
	b.sync_h_opens = b.active_log.opens
	b.sync_h_dev = b.active_log.dev
	b.sync_h_ino = b.active_log.ino
	return b.sync_h
}

// sync_drop lets go of the backend's hold on the shared sync descriptor
pub fn (mut b PackObjectBackend) sync_drop() {
	if b.sync_h != unsafe { nil } {
		b.sync_h.release()
		b.sync_h = unsafe { nil }
	}
}

// log_dev — the device of the log `fd` is open on (sync_dev_of's answer, read
// once a backend: every log of the store is in its directory), for the
// leader's device flush (active_log_fsync_on; cx-private#2037 P32X)
pub fn (mut b PackObjectBackend) log_dev(fd int) u64 {
	if b.log_dev_k == 0 {
		b.log_dev_k = sync_dev_of(fd)
	}
	return b.log_dev_k
}

// active_get answers an object the log holds, or none.
fn (b &PackObjectBackend) active_get(key []u8) ?[]u8 {
	if b.active.mode == li_mode_hash {
		return b.active_get_hashed(key)
	}
	if i := b.active.find(key) {
		l := b.active.loc(i)
		// #784 S0: through the log's held descriptor when it is live (an open +
		// close per read was ~15 % of a journal append's thread: the head
		// refresh reads its alias document back from the log every append);
		// matched with no joined path (cx-platform-store#174: one a read)
		if fd := b.active_log.read_fd_in(b.dir, pack_active_name) {
			if d := active_log_pread_fd(fd, l.off, l.len) {
				return d
			}
		}
		path := b.active_path()
		if fd := b.active_log.read_fd_on(path) {
			if d := active_log_pread_fd(fd, l.off, l.len) {
				return d
			}
		}
		return active_log_pread(path, l.off, l.len)
	}
	return none
}

// active_get_held is active_get with the payload read into `held`, a buffer the caller reuses
// (grown to the payload, never shrunk): valid until the next read into `held`
// (https://github.com/cx-home/cx-platform-store/issues/174: a wide load's reads, a payload
// allocated an object). none where the platform has no positioned read (active_get then).
fn (b &PackObjectBackend) active_get_held(key []u8, mut held []u8) ?[]u8 {
	if b.active.mode == li_mode_hash {
		return b.active_get_held_hashed(key, mut held)
	}
	i := b.active.find(key) or { return none }
	l := b.active.loc(i)
	// https://github.com/cx-home/cx-platform-store/issues/207: from a checkpoint's rename to the
	// next append the held descriptor answers no read. The log is opened for this one read then
	// (as active_get's own fallback opens it), so the payload still lands in `held`: a compaction
	// checkpoints between its walk and its pack write, and each live blob was a fresh allocation
	mut own := -1
	defer {
		if own >= 0 {
			active_log_close(own)
		}
	}
	fd := b.active_log.read_fd_in(b.dir, pack_active_name) or {
		own = active_log_open_ro(b.active_path())
		own
	}
	if fd < 0 {
		return none
	}
	if held.cap < l.len {
		held = []u8{cap: l.len + l.len / 2}
	}
	unsafe {
		held.len = l.len
	}
	if !active_log_pread_held_fd(fd, l.off, mut held) {
		return none
	}
	return held
}

// pack_active_whole_at — the end (past its CRC) of a whole record starting at
// `at` in `d` — its two lengths fit in `d` and its CRC holds — or -1.
fn pack_active_whole_at(d []u8, at int) int {
	if at < 0 || at + 8 > d.len {
		return -1
	}
	end := i64(at) + 8 + i64(pack_active_get_u32(d, at)) + i64(pack_active_get_u32(d, at + 4))
	if end + 4 > i64(d.len) {
		return -1
	}
	e := int(end)
	if crc32_ieee(d[at..e]) != pack_active_get_u32(d, e) {
		return -1
	}
	return e + 4
}

// pack_active_resync (cx-platform-store#177) — after a record at `bad` that
// fails its check, the first offset past it where a chain of whole records
// starts and runs to the end of the log (or to a tail of zero bytes, the one
// a block give-back leaves); -1 when there is none, i.e. a torn tail. Each
// byte offset after `bad` is tried as a record start (the bad record's own
// lengths may be the damaged bytes, so its end cannot be trusted); a start
// counts only when its CRC holds and the chain from it reaches the end, so a
// record-shaped run inside a torn record's payload does not count unless it
// ends exactly where the log ends. Read only at an open that found a bad
// record: a whole log never comes here.
fn pack_active_resync(d []u8, bad int) int {
	for p in bad + 1 .. d.len - 11 {
		mut q := pack_active_whole_at(d, p)
		if q < 0 {
			continue
		}
		for q < d.len {
			n := pack_active_whole_at(d, q)
			if n < 0 {
				break
			}
			q = n
		}
		mut zeros := true
		for i in q .. d.len {
			if d[i] != 0 {
				zeros = false
				break
			}
		}
		if zeros {
			return p
		}
	}
	return -1
}

// pack_active_blk — the block a file system makes durable as a unit, for the
// unfinished-flush rule of active_replay (cx-platform-store#177 C1)
const pack_active_blk = 4096

// pack_active_zero_block — the file offset of the first pack_active_blk block,
// aligned at pack_active_blk in the file, that lies wholly inside d[from..to]
// and holds only zero bytes; -1 when there is none
fn pack_active_zero_block(d []u8, from int, to int) int {
	mut a := (from + pack_active_blk - 1) / pack_active_blk * pack_active_blk
	for a + pack_active_blk <= to && a + pack_active_blk <= d.len {
		mut zero := true
		for i in a .. a + pack_active_blk {
			if d[i] != 0 {
				zero = false
				break
			}
		}
		if zero {
			return a
		}
		a += pack_active_blk
	}
	return -1
}

// pack_active_older_block — the record at `bad` fails its check because its block was
// left at an older durable form (cx-platform-store#214): the log only appends, so such a
// block reads zeros from the first record it lacks to its end. `next` is where whole
// records resume. A record has zeros of its own there: its lengths are big-endian and a
// key is 32 bytes, 1, or none (a refs record), so
//   - 1 to 3 bytes: zero in every record, the older form is the newer one, and a bad
//     record is damage;
//   - 4 to 7 bytes: zero in a refs record only. Read with its lengths as they stand it
//     ends at `next`: damage. A longer key's record read so ends short of its own end;
//   - 8 bytes or more: both lengths zero, which no record has.
fn pack_active_older_block(d []u8, bad int, next int) bool {
	end := (bad / pack_active_blk + 1) * pack_active_blk
	if end > d.len || end - bad < 4 {
		return false
	}
	for i in bad .. end {
		if d[i] != 0 {
			return false
		}
	}
	return end - bad >= 8 || i64(bad) + 12 + i64(pack_active_get_u32(d, bad + 4)) != i64(next)
}

// pack_active_unborn — the append at `bad` was never finished: both lengths of its first record
// are zero. An append through the log's map stores those 8 bytes last (held_map.v, #213 piece
// A), and the space it goes into was zeros, so a block written out, or left behind, in the
// middle of one reads so, whatever of its other bytes are there. No record has both zero.
// It is damage all the same when the rest of the block is not what such an append leaves: it
// lies in this one block, and the next append starts after it is finished, so the block holds
// only its own later records (a refs or lineage record is an append's last), then zeros, or it
// ends where the block does. A record that runs on into the next block is another append's.
fn pack_active_unborn(d []u8, bad int) bool {
	if !pack_active_zeros(d, bad, bad + 8) {
		return false
	}
	mut stop := (bad / pack_active_blk + 1) * pack_active_blk
	if bad + 8 > stop {
		return false // lengths across a block's edge: no append through the map starts there
	}
	if stop > d.len {
		stop = d.len
	}
	mut p := bad + 8
	for p < stop {
		q := pack_active_whole_at(d, p)
		if q < 0 {
			p++
			continue
		}
		if q > stop {
			return false
		}
		klen := pack_active_get_u32(d, p)
		if klen == 0 || (klen == 1 && d[p + 8] == pack_active_compact_key) {
			return pack_active_zeros(d, q, stop)
		}
		p = q
	}
	return d[stop - 1] == 0 || stop == d.len || pack_active_whole_at(d, stop) >= 0
		|| pack_active_zeros(d, stop, stop + 8)
}

// pack_active_zeros — [from, to) lies in `d` and is all zero
fn pack_active_zeros(d []u8, from int, to int) bool {
	if to > d.len {
		return false
	}
	for i in from .. to {
		if d[i] != 0 {
			return false
		}
	}
	return true
}

// LogWindow — a log read front to back through ONE buffer
// (https://github.com/cx-home/v/issues/125 V11: an open read the whole log into memory and
// copied every record out of it; a log closed with 16 MB in it cost 32 MB there). The window is
// the run reader's (run_records): as long as it, or as the longest record met and 1/8.
struct LogWindow {
	size int // the log's bytes when it was opened
mut:
	fd   int = -1 // no descriptor (Windows): buf holds the whole log
	buf  []u8
	woff int // the log offset the buffer holds from
	wlen int // and the bytes it holds
	bad  bool // a read failed
}

fn log_window(path string, buf []u8) ?LogWindow {
	fd := active_log_open_ro(path)
	if fd < 0 {
		d := os.read_bytes(path) or { return none }
		return LogWindow{
			size: d.len
			buf:  d
			wlen: d.len
		}
	}
	// the open file's size, not the path's: a live writer's seal may have put a new log there
	size := active_log_size(fd)
	// #226 S4: the view limit (max_int; a test lowers it): an int offset reads the log
	if size < 0 || size > active_log_view_max() {
		C.close(fd)
		return none
	}
	return LogWindow{
		size: int(size)
		fd:   fd
		buf:  buf
	}
}

// at — the log's `n` bytes from `off`, in the window: valid until the next call. none past the
// log's end, or when a read fails (`bad`).
fn (mut w LogWindow) at(off int, n int) ?[]u8 {
	if off < 0 || n < 0 || i64(off) + i64(n) > i64(w.size) {
		return none
	}
	if off >= w.woff && off + n <= w.woff + w.wlen {
		return w.buf[off - w.woff..off - w.woff + n]
	}
	if w.fd < 0 {
		return none
	}
	if w.buf.len < n || w.buf.len == 0 {
		w.buf = []u8{len: if n > run_records_window { n + n / 8 } else { run_records_window }}
	}
	w.wlen = 0
	want := if w.size - off < w.buf.len { w.size - off } else { w.buf.len }
	got := active_log_pread_into(w.fd, mut w.buf, want, i64(off))
	if got < n {
		w.bad = true
		return none
	}
	w.woff = off
	w.wlen = got
	return w.buf[..n]
}

// whole_at — the end (past its CRC) of a whole record starting at `at`, or -1
// (pack_active_whole_at over the window, which then holds the record)
fn (mut w LogWindow) whole_at(at int) int {
	h := w.at(at, 8) or { return -1 }
	end := i64(at) + 8 + i64(pack_active_get_u32(h, 0)) + i64(pack_active_get_u32(h, 4))
	if end + 4 > i64(w.size) {
		return -1
	}
	n := int(end) + 4 - at
	d := w.at(at, n) or { return -1 }
	return if pack_active_whole_at(d, 0) == n { at + n } else { -1 }
}

// zeros_from — the log holds only zeros from `off` to its length: the space its writer
// keeps written ahead (#213), or the byte an interrupted give-back left
fn (mut w LogWindow) zeros_from(off int) bool {
	mut p := off
	for p < w.size {
		n := if w.size - p < 16384 { w.size - p } else { 16384 }
		d := w.at(p, n) or { return false }
		for c in d {
			if c != 0 {
				return false
			}
		}
		p += n
	}
	return true
}

// all — the log's bytes, whole, from the file the window reads (its `size` of them)
fn (mut w LogWindow) all() ![]u8 {
	if w.fd < 0 {
		return w.buf
	}
	mut d := []u8{len: w.size}
	if active_log_pread_into(w.fd, mut d, w.size, 0) != w.size {
		return error('a short read')
	}
	return d
}

fn (mut w LogWindow) close() {
	if w.fd >= 0 {
		C.close(w.fd)
		w.fd = -1
	}
}

// active_replay reads the log at open: the longest valid prefix becomes the
// in-memory set (each key marked durable), a torn tail is cut off, and an
// object a pack already holds (a crash after a seal's rename) is skipped.
// Answers the replayed entries for load_objects to materialize; with `bodies`
// false (seed_index: an open that materializes nothing) none, and an object's
// body is checked where it lies, not copied.
fn (mut b PackObjectBackend) active_replay(bodies bool) ![]KeyedPayload {
	b.active = LogIndex{}
	b.active_bytes = 0
	b.runs_dead = 0
	b.runs_dead_at = []int{}
	b.active_refs = []string{}
	b.active_refs_base = 0
	b.active_text_refs = false
	b.active_lin = []string{}
	b.active_lin_base = 0
	b.rec_arena.free_all() // P22X step 3: the records it held are dropped above
	b.active_lin_off = false // no log yet: the first flush creates a v5 one
	b.lin_full = false
	b.seal_due = false
	b.active_gen = 0
	b.active_runs = []ActiveLoc{}
	b.run_bytes = 0
	b.run_pending = [][]u8{}
	b.log_v6 = b.runs_on // no log yet: the first flush creates one in the backend's form
	path := b.active_path()
	if b.cut_name_owed {
		b.cut_name_settle(path)!
	}
	if !os.exists(path) {
		return []KeyedPayload{}
	}
	b.log_v6 = false
	b.active_lin_off = true
	mut w := log_window(path, unsafe { b.run_window }) or {
		return error('cxstore: active log ${path} unreadable')
	}
	b.run_window = []u8{}
	defer {
		w.close()
		if !w.bad && w.buf.len <= pack_active_keep_flush {
			b.run_window = w.buf // the next reader's: the run directory's load (run_records)
		}
	}
	d := w.at(0, if w.size < pack_active_hdr2 { w.size } else { pack_active_hdr2 }) or {
		return error('cxstore: active log ${path} unreadable')
	}
	mut at := 0
	if d.len >= pack_active_hdr2 && d[..pack_active_magic6.len].bytestr() == pack_active_magic6 {
		b.active_gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		b.active_lin_off = false
		b.lin_full = false
		b.log_v6 = true
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic5.len].bytestr() == pack_active_magic5 {
		b.active_gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		b.active_lin_off = false
		b.lin_full = false
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic4.len].bytestr() == pack_active_magic4 {
		b.active_gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		b.active_lin_off = false
		b.lin_full = true
	} else if d.len >= pack_active_hdr2
		&& d[..pack_active_magic3.len].bytestr() == pack_active_magic3 {
		b.active_gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
	} else if d.len >= pack_active_hdr2
		&& d[..pack_active_magic2.len].bytestr() == pack_active_magic2 {
		b.active_gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		b.active_text_refs = true
	} else if d.len >= pack_active_magic.len
		&& d[..pack_active_magic.len].bytestr() == pack_active_magic {
		at = pack_active_magic.len
		b.active_text_refs = true
	} else {
		return error('cxstore: active log ${path} has no ${pack_active_magic4} header — not a log this engine wrote')
	}
	mut good := at
	mut out := []KeyedPayload{}
	for at + 8 <= w.size {
		next_at := w.whole_at(at)
		if next_at < 0 {
			break
		}
		rec := w.at(at, next_at - at) or { break }
		klen := int(pack_active_get_u32(rec, 0))
		blen := int(pack_active_get_u32(rec, 4))
		at = next_at
		good = at
		if klen == 1 && rec[8] == pack_active_run_key && b.log_v6 {
			// a run record (v6): its body stays in the file; the store reads it
			// by place (run_blob)
			b.active_runs << ActiveLoc{
				off: i64(at - 4 - blen)
				len: blen
			}
			b.active_bytes += blen
			b.run_bytes += blen
			continue
		}
		key := rec[8..8 + klen].clone()
		blob := if bodies || klen < 2 {
			rec[8 + klen..8 + klen + blen].clone()
		} else {
			rec[8 + klen..8 + klen + blen]
		}
		if klen == 0 {
			// a refs record (v2, v3): one flush's manifest lines — packed in a
			// v3 log; a malformed packed record is corruption, never text
			lines := if b.active_text_refs {
				blob.bytestr()
			} else {
				(digest_unpack(blob) or {
					return error('cxstore: active log ${path}: a refs record is malformed: ${err.msg()}')
				}).bytestr()
			}
			b.active_refs << b.rec_keep(lines)
			b.active_bytes += lines.len
			continue
		}
		if klen == 1 && ((key[0] == pack_active_lin_key && !b.active_lin_off)
			|| (key[0] == pack_active_compact_key && !b.active_lin_off && !b.lin_full)) {
			// a lineage record (v4; compact `C` in a v5 log): one flush's refs lines and act records
			refs, acts := if key[0] == pack_active_compact_key {
				pack_active_compact_split(blob) or {
					return error('cxstore: active log ${path}: a compact lineage record is malformed: ${err.msg()}')
				}
			} else {
				pack_active_lin_split(blob) or {
					return error('cxstore: active log ${path}: a lineage record is malformed: ${err.msg()}')
				}
			}
			if refs != '' {
				b.active_refs << b.rec_keep(refs)
				b.active_bytes += refs.len
			}
			b.active_lin << b.rec_keep(acts)
			b.active_bytes += acts.len
			continue
		}
		if b.active.has_in(key, LiSrc{ path: path }) {
			continue
		}
		if !b.keyed && compare_bytes(object_name(blob), key) != 0 {
			return error('cxstore: active log ${path} holds keyed (encrypted) records — reopen the store with its encrypt-key-id')
		}
		if bodies {
			out << KeyedPayload{
				key:  key
				blob: blob
			}
		}
		if b.packs_have(key) {
			continue // sealed into a pack before a crash cut the reset
		}
		_ := b.active.add_in(key, ActiveLoc{
			off: i64(at - 4 - blen)
			len: blen
		}, LiSrc{ path: path })
		b.active_bytes += blob.len
	}
	if w.bad {
		return error('cxstore: active log ${path} unreadable')
	}
	if good < w.size {
		if w.zeros_from(good) {
			b.active_zeros_cut(path, good)!
			return out
		}
		b.active_replay_tail(path, good, mut w)!
	}
	return out
}

// cut_side — the file the bytes of a cut are kept in: `name`, or `name-2`, `name-3` … past the files that
// keep another cut's (a cut does not change the log's generation, so a second unfinished flush at the
// same offset has the same name: cx-platform-store#216). A file that holds these bytes, or the first of
// them (a crash inside this same cut), is written again: the log still has them all
fn cut_side(name string, bytes []u8) string {
	mut p := name
	for n := 2; os.exists(p); n++ {
		if os.file_size(p) <= u64(bytes.len) {
			if have := os.read_bytes(p) {
				if have == bytes[..have.len] {
					break
				}
			}
		}
		p = '${name}-${n}'
	}
	return p
}

// cut_write writes `path` whole and flushes it `full`; `what`: 1 the kept bytes, 2 the new log.
// Every byte is in the file or it errors and takes the file away: what it writes replaces a log
// (a full disk answers a write with a short count, and os.File.write and flush do not say so)
fn (b &PackObjectBackend) cut_write(path string, all []u8, what int) ! {
	b.cut_write_all(path, if b.cut_short == what { all[..all.len - 1] } else { all }, all.len) or {
		os.rm(path) or {}
		return err
	}
}

fn (b &PackObjectBackend) cut_write_all(path string, bytes []u8, want int) ! {
	mut f := os.create(path)!
	defer {
		f.close()
	}
	held_write_all(f.fd, bytes)!
	if !durable_sync(f.fd, .full) {
		return error('the flush of ${path} failed')
	}
	have := os.file_size(path)
	if have != u64(want) {
		return error('${path} holds ${have} of ${want} bytes')
	}
}

// dir_sync makes the names in `dir` durable (Windows: no descriptor of a directory, nothing
// to flush)
fn dir_sync(dir string) ! {
	fd := active_log_open_ro(dir)
	if fd < 0 {
		$if windows {
			return
		}
		return error('directory ${dir} does not open')
	}
	if !active_log_fsync(fd, .full) {
		return error('the flush of directory ${dir} failed')
	}
}

// cut_step — a test's power loss between the steps of the cut: the open stops after step
// `cut_stop` (1 the cut bytes kept, 2 the new log written, 3 renamed over the old; 0: never)
fn (b &PackObjectBackend) cut_step(n int) ! {
	if b.cut_stop == n {
		return error('cxstore: the open stopped at step ${n} of the cut')
	}
}

// cut_name_settle — the last step of the cut. seed_index runs its scan again when one fails, and
// the second scan finds the log whole: the step stays owed until it is done, so a failure here
// fails the open
fn (mut b PackObjectBackend) cut_name_settle(path string) ! {
	b.cut_step(3)!
	// the name is durable before an append to the new log can be acknowledged
	dir_sync(os.dir(path)) or {
		return error('cxstore: active log ${path}: cutting a torn tail failed: ${err.msg()}')
	}
	b.cut_name_owed = false
}

// active_zeros_cut — the zeros past the log's last record go, in place: no record is
// written again (a read-only open leaves them, its walk stopped before them)
fn (mut b PackObjectBackend) active_zeros_cut(path string, good int) ! {
	if b.read_only {
		return
	}
	mut f := os.open_file(path, 'r+') or {
		return error('cxstore: active log ${path}: cutting the zeros past its end failed: ${err.msg()}')
	}
	ok := held_cut(f.fd, i64(good))
	f.close()
	if !ok {
		return error('cxstore: active log ${path}: cutting the zeros past its end failed')
	}
	held_replaced()
}

// active_replay_tail — the log holds bytes past its last whole record: a torn
// tail is cut off, damage to committed records refuses the open. Read whole
// here (an open that found a bad record is rare).
fn (mut b PackObjectBackend) active_replay_tail(path string, good int, mut w LogWindow) ! {
	// the file the walk read, not the path again: beside a read-only open a live writer's
	// seal may have put a new log there
	d := w.all() or {
		return error('cxstore: active log ${path} unreadable: ${err.msg()}')
	}
	if b.read_only && pack_active_whole_at(d, good) >= 0 {
		// the record the walk stopped at is whole now: a live writer finished it between the
		// two reads. This open answers the log as it was before that append
		return
	}
	if good < d.len {
		// cx-platform-store#177: a record that fails its check with WHOLE
		// records after it is not a torn tail — a crash leaves nothing whole
		// after the append that never returned — it is damage to committed
		// records. Refuse the open; the log stays as it is.
		next := pack_active_resync(d, good)
		if next >= 0 {
			// ... unless the bad span holds a whole zero block aligned at
			// pack_active_blk in the file: a flush is ONE write of many
			// records, and a power loss may leave a later block of it durable
			// and an earlier one never written (zeros). Read as an unfinished
			// flush (design-store151o C1, ASK-2): cut as a torn tail, but
			// first keep the bytes cut in a sibling file and say so on stderr.
			// The bad span may be shorter than a block (cx-platform-store#214): a
			// block the log had partly filled, left at that older durable form,
			// reads zeros from the first record it lacks to its end.
			mut z := pack_active_zero_block(d, good, next)
			if z < 0 && pack_active_older_block(d, good, next) {
				z = good
			}
			if z < 0 && pack_active_unborn(d, good) {
				z = good
			}
			if z < 0 && b.read_only {
				// beside a live writer one read of the log may hold a record's bytes from
				// before it was written and a later record's from after (#213: the length
				// read first no longer bounds the records): look again
				again := w.all() or { []u8{} }
				if pack_active_whole_at(again, good) >= 0 {
					return
				}
			}
			if z < 0 {
				return error('cxstore: active log ${path}: the record at offset ${good} fails its check and whole records follow it from offset ${next} to the end — damage to committed records, not a torn tail; the open is refused and the log is left as it is')
			}
			if b.read_only {
				return
			}
			side := cut_side('${path}.cut-${b.active_gen:016x}-${good}', d[good..])
			b.cut_write(side, d[good..], 1) or {
				return error('cxstore: active log ${path}: an unfinished flush at offset ${good}: keeping its ${d.len - good} bytes in ${side} failed (${err.msg()}); the open is refused and the log is left as it is')
			}
			dir_sync(os.dir(path)) or {
				return error('cxstore: active log ${path}: an unfinished flush at offset ${good}: keeping its ${d.len - good} bytes in ${side} failed (${err.msg()}); the open is refused and the log is left as it is')
			}
			b.cut_step(1)!
			eprintln('cxstore: active log ${path}: an unfinished flush at offset ${good} (zeros at ${z}, whole records from ${next}) — cut as a torn tail; the ${d.len - good} bytes cut are kept in ${side}')
		}
		if b.read_only {
			// a live writer's append may be in progress here: only a writable
			// open, which owns the log, may cut it
			return
		}
		// a torn tail: the append that never returned. Cut it, so the next
		// append follows the last whole record — by rewriting the whole prefix
		// to a temp sibling and renaming it over the log (atomic; vlib's
		// os.truncate opens with O_TRUNC, which zeroes the prefix it keeps).
		// The new log is on media before it takes the name (cx-platform-store#215): a
		// rename can reach the disk before the bytes it names, and a power loss then left
		// the log empty. `full` whatever the store's level: the records kept may have been
		// acknowledged at `full` by an earlier open.
		tmp := path + '.tmp'
		b.cut_write(tmp, d[..good], 2) or {
			return error('cxstore: active log ${path}: cutting a torn tail failed: ${err.msg()}')
		}
		b.cut_step(2)!
		os.mv(tmp, path) or {
			os.rm(tmp) or {}
			return error('cxstore: active log ${path}: cutting a torn tail failed: ${err.msg()}')
		}
		held_replaced()
		b.cut_name_owed = true
		b.cut_name_settle(path)!
	}
}

// LeadIo — a log append whose place was taken under the op-lock and whose
// bytes the group-commit leader writes after letting the lock go
// (cx-private#2037 P24X, CX_2037_LEADIO). `state`: 0 unwritten, 1 being
// written, 2 written, 3 the write failed (`err`). Whoever moves it from 0 to
// 1 writes it: the leader after the lock (leadio_write), or the next use of
// the log under the lock (leadio_settle), which then publishes it.
@[heap]
pub struct LeadIo {
mut:
	buf   []u8
	cuts  []AppendCut // its large objects' bodies, written at their places in buf (#197)
	rel   []i64
	fd    int
	base  i64
	off   i64 = -1 // where the bytes go in a log written by place (#213); -1: at its end
	map   &HeldMap = unsafe { nil } // the map they go through (#213 piece A), held until then
	n     int
	refs  string
	lin   string
	path  string
	state u64
	// reserve — the log's block reservation this append owes, made by its
	// writer before the write (P22X, CX_2037_RESOFF; 0 = none); owned — the
	// bytes the log's blocks held after it (0 = not read), which the settle
	// gives the log's owner (its next reservation is due from there)
	reserve i64
	owned   i64
	// cx-platform-store#151: the commit's run records in `buf` — the first
	// `nruns` staged runs, at `run_rel` — stay staged until the settle
	// publishes them (as the objects stay pending)
	nruns   int
	run_rel []i64
pub mut:
	err string
}

// set_leadio — the next flushes' log append is written by the caller after
// the op-lock (P24X); off: as before
pub fn (mut b PackObjectBackend) set_leadio(on bool) {
	b.leadio_on = on
}

// leadio_pending — the deferred append not yet published, or nil
pub fn (b &PackObjectBackend) leadio_pending() &LeadIo {
	return b.leadio
}

// leadio_write writes `io`'s bytes unless someone else took them; in both
// cases it answers once they are written (true) or failed (false).
fn leadio_claim(mut io LeadIo) bool {
	mut exp := u64(0)
	return C.atomic_compare_exchange_strong_u64(voidptr(&io.state), &exp, u64(1))
}

pub fn leadio_write(mut io LeadIo) bool {
	if leadio_claim(mut io) {
		io.write_now(false)
	} else {
		for stdatomic.load_u64(&io.state) < 2 {
			time.sleep(20 * time.microsecond)
		}
	}
	return stdatomic.load_u64(&io.state) == 2
}

// write_now writes the append's bytes; first the log reservation it owes
// (P22X RESOFF), off the op-lock unless `locked` (a settle writes it)
fn (mut io LeadIo) write_now(locked bool) {
	if io.reserve > 0 {
		if held_reserve_owed(io.fd, io.reserve, locked) {
			io.owned = held_owned(io.fd)
		}
		io.reserve = 0
	}
	defer {
		if io.map != unsafe { nil } {
			io.map.release()
		}
	}
	held_append_at(io.map, io.fd, io.off, io.buf, io.cuts) or {
		io.err = err.msg()
		stdatomic.store_u64(&io.state, 3)
		return
	}
	stdatomic.store_u64(&io.state, 2)
}

// leadio_settle — the deferred append, written (here, under the op-lock,
// when its leader has not begun it) and published; a failed write closes the
// log (its tail may be torn) and the append is made again, as a flush would
// make it.
pub fn (mut b PackObjectBackend) leadio_settle() ! {
	if b.leadio == unsafe { nil } {
		return
	}
	mut io := b.leadio
	b.leadio = unsafe { nil }
	ts := time.sys_mono_now()
	if leadio_claim(mut io) {
		b.active_log.writes++
		io.write_now(true)
		// P26X READ: the leader had not begun its write when this use of the
		// log came: written here, under the op-lock
		lio_count(0, ts)
	} else {
		w := stdatomic.load_u64(&io.state) < 2
		for stdatomic.load_u64(&io.state) < 2 {
			time.sleep(20 * time.microsecond)
		}
		// ... its write was running: waited out here (under the op-lock)
		lio_count(if w { 1 } else { 2 }, ts)
	}
	mut base := io.base
	if io.owned > b.active_log.owned {
		// P22X RESOFF: the blocks the writer's reservation left the log owning
		b.active_log.owned = io.owned
	}
	if stdatomic.load_u64(&io.state) != 2 {
		b.active_log.size = io.base // what was written of it goes (a log written by place)
		b.active_log.close()
		if !b.active_log.append_parts(io.path, io.buf, io.cuts, false)! {
			return error('cxstore: active log ${io.path} unwritable: ${io.err}')
		}
		base = b.active_log.appended_at()
	}
	if io.nruns > 0 {
		b.run_publish(base, io.run_rel, io.nruns)
	}
	b.active_publish(base, io.rel, io.n, io.refs, io.lin)!
}

// P26X READ (cx-private#2037, trace only): what an append's step still does
// under the op-lock with CX_2037_LEADIO=1 — 0 the previous leader's write,
// not begun, written here; 1 its write running, waited out; 2 its write done
// (publish only); 3 an append not deferred (no deferred sync); 4 refused by
// the log (append_defer false). Count and us each.
__global (
	g_lio_n  [6]u64
	g_lio_us [6]u64
)

fn lio_count(k int, ts u64) {
	stdatomic.add_u64(&g_lio_n[k], 1)
	stdatomic.add_u64(&g_lio_us[k], int((time.sys_mono_now() - ts) / 1000))
}

// leadio_stats_line — the counters above, for the gc-steps line
pub fn leadio_stats_line() string {
	names := ['settle-wrote', 'settle-waited', 'settle-done', 'no-defer', 'defer-refused']
	mut out := 'lio'
	for k, n in names {
		out += ' ${n}=${stdatomic.load_u64(&g_lio_n[k])}/${stdatomic.load_u64(&g_lio_us[k])}us'
	}
	return out
}

// log_writes — the log appends this backend wrote itself (under the
// op-lock): the P24X red test's counter
pub fn (b &PackObjectBackend) log_writes() u64 {
	return b.active_log.writes
}

// ── the compact lineage record (cx-platform-store#151, RULING (OPERATOR)
// LOG-151 (a) item 3) ──
//
// A v5 log's lineage records are keyed `C` (pack_active_compact_key): the `L`
// record's body (a u32 length, the refs lines packed, the acts packed) with
// every packed digest that repeats an earlier one OF THE SAME RECORD written
// as a 3-byte reference to it — FE 03 <i> for an address (FE 01 <32 B>), FE
// 04 <i> for bare hex (FE 02 <32 B>); i counts the record's distinct 32-byte
// values in order of first appearance, refs part first, at most 255 (past
// that a value is written whole). A journal append's record names its entry
// doc's address ~5 times; on the cx-platform-connector#75 row the record
// falls from ~710 to ~460 bytes. Expanded, it is byte for byte the `L` body,
// so the refs lines, the acts and every address and hash are unchanged. A v5
// log reads `L` records too (a v4 log's carried records are rewritten at the
// reset); a binary that knows only v4 refuses a v5 log by its magic.
const pack_active_compact_key = u8(`C`)
const pack_compact_max = 255

// pack_compact_find — the index of the 32 bytes at src[at..] in `tab`, or -1
fn pack_compact_find(tab []u8, src []u8, at int) int {
	n := tab.len / 32
	for k in 0 .. n {
		mut same := true
		for j in 0 .. 32 {
			if tab[k * 32 + j] != src[at + j] {
				same = false
				break
			}
		}
		if same {
			return k
		}
	}
	return -1
}

// pack_compact_into appends `src` (digest-packed bytes) to `out` compact,
// against the record's table `tab` (its distinct values so far)
fn pack_compact_into(src []u8, mut tab []u8, mut out []u8) {
	mut i := 0
	for i < src.len {
		c := src[i]
		if c == digest_pack_escape && i + 1 < src.len {
			t := src[i + 1]
			if (t == dpk_address || t == dpk_hex) && i + 34 <= src.len {
				k := pack_compact_find(tab, src, i + 2)
				if k >= 0 {
					out << digest_pack_escape
					out << if t == dpk_address { u8(0x03) } else { u8(0x04) }
					out << u8(k)
				} else {
					if tab.len / 32 < pack_compact_max {
						unsafe { tab.push_many(&src[i + 2], 32) }
					}
					unsafe { out.push_many(&src[i], 34) }
				}
				i += 34
				continue
			}
			unsafe { out.push_many(&src[i], 2) }
			i += 2
			continue
		}
		out << c
		i++
	}
}

// pack_compact_expand gives back the digest-packed bytes pack_compact_into
// was given (the same table rule, read in the same order)
fn pack_compact_expand(src []u8, mut tab []u8) ![]u8 {
	mut out := []u8{cap: src.len + src.len / 2}
	mut i := 0
	for i < src.len {
		c := src[i]
		if c != digest_pack_escape {
			out << c
			i++
			continue
		}
		if i + 1 >= src.len {
			return error('a compact record ends inside an escape')
		}
		t := src[i + 1]
		if t == dpk_address || t == dpk_hex {
			if i + 34 > src.len {
				return error('a compact record ends inside a digest')
			}
			if tab.len / 32 < pack_compact_max {
				tab << src[i + 2..i + 34]
			}
			out << src[i..i + 34]
			i += 34
		} else if t == 0x03 || t == 0x04 {
			if i + 2 >= src.len {
				return error('a compact record ends inside a reference')
			}
			k := int(src[i + 2])
			if k * 32 + 32 > tab.len {
				return error('a compact record refers to digest ${k} of ${tab.len / 32}')
			}
			out << digest_pack_escape
			out << if t == 0x03 { dpk_address } else { dpk_hex }
			out << tab[k * 32..k * 32 + 32]
			i += 3
		} else {
			out << src[i..i + 2]
			i += 2
		}
	}
	return out
}

// pack_active_put_compact_record frames one flush's refs lines and acts as a
// compact record (key `C`) onto the end of `buf`
fn pack_active_put_compact_record(mut buf []u8, refs string, lin string) {
	rp := if refs == '' { []u8{} } else { digest_pack_form(refs.bytes()) }
	lp := digest_pack_form(lin.bytes())
	mut tab := []u8{cap: 32 * 8}
	mut body := []u8{cap: 4 + rp.len + lp.len}
	body << [u8(0), 0, 0, 0]
	pack_compact_into(rp, mut tab, mut body)
	rl := body.len - 4
	body[0] = u8(rl >> 24)
	body[1] = u8(rl >> 16)
	body[2] = u8(rl >> 8)
	body[3] = u8(rl)
	pack_compact_into(lp, mut tab, mut body)
	at := buf.len
	pack_active_put_u32(mut buf, 1)
	pack_active_put_u32(mut buf, u32(body.len))
	buf << pack_active_compact_key
	buf << body
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// put_compact_record is pack_active_put_compact_record framed straight into
// the flush's append buffer, its texts packed in the backend's kept buffers
// (refs_pack, lin_pack, cmp_tab; only the flush, under the op-lock, frames
// records): no buffer of its own a flush (cx-private#2037 P22X step 4's bound)
fn (mut b PackObjectBackend) put_compact_record(mut buf []u8, refs string, lin string) {
	rl := unsafe { refs.str.vbytes(refs.len) }
	ll := unsafe { lin.str.vbytes(lin.len) }
	rp := if refs == '' { []u8{} } else { pack_form_kept(rl, mut b.refs_pack) }
	lp := pack_form_kept(ll, mut b.lin_pack)
	mut tab := unsafe { b.cmp_tab }
	if tab.cap < 32 * pack_compact_max {
		tab = []u8{cap: 32 * pack_compact_max}
	}
	unsafe {
		tab.len = 0
	}
	at := buf.len
	pack_active_put_u32(mut buf, 1)
	pack_active_put_u32(mut buf, 0)
	buf << pack_active_compact_key
	pack_active_put_u32(mut buf, 0)
	s0 := buf.len
	pack_compact_into(rp, mut tab, mut buf)
	rlen := buf.len - s0
	pack_compact_into(lp, mut tab, mut buf)
	blen := buf.len - (at + 9)
	for k in 0 .. 4 {
		buf[at + 4 + k] = u8(u32(blen) >> (24 - 8 * k))
		buf[at + 9 + k] = u8(u32(rlen) >> (24 - 8 * k))
	}
	b.cmp_tab = tab
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

fn pack_active_compact_record(refs string, lin string) []u8 {
	mut rec := []u8{}
	pack_active_put_compact_record(mut rec, refs, lin)
	return rec
}

// pack_active_compact_split — a compact record's body as (refs lines, acts)
fn pack_active_compact_split(blob []u8) !(string, string) {
	if blob.len < 4 {
		return error('a compact lineage record shorter than its length field')
	}
	rl := int(pack_active_get_u32(blob, 0))
	if rl < 0 || 4 + rl > blob.len {
		return error('a compact lineage record whose refs part overruns it')
	}
	mut tab := []u8{cap: 32 * 8}
	rp := pack_compact_expand(blob[4..4 + rl], mut tab)!
	lp := pack_compact_expand(blob[4 + rl..], mut tab)!
	refs := if rl == 0 { '' } else { digest_unpack(rp)!.bytestr() }
	return refs, digest_unpack(lp)!.bytestr()
}


// pack_active_create_v4 — a fresh v4 log (its header only, fsynced): the log
// a v4 log's flush, built in that form, goes to when its file went missing
fn pack_active_create_v4(path string, gen u64) ! {
	mut h := pack_active_magic4.bytes()
	pack_active_put_u32(mut h, u32(gen >> 32))
	pack_active_put_u32(mut h, u32(gen))
	mut f := os.create(path) or { return error('cxstore: active log ${path} uncreatable: ${err.msg()}') }
	f.write(h) or {
		f.close()
		return error('cxstore: active log ${path} header write failed: ${err.msg()}')
	}
	f.flush()
	if !durable_sync(f.fd, .full) {
		f.close()
		return error('cxstore: active log ${path} header fsync failed')
	}
	f.close()
}

// active_lineage_record — a lineage record's body read as (refs lines, acts):
// `key` `L` (the v4 form) or `C` (compact); the store's tests read logs by it
pub fn active_lineage_record(key u8, blob []u8) !(string, string) {
	if key == pack_active_compact_key {
		return pack_active_compact_split(blob)
	}
	return pack_active_lin_split(blob)
}

// ── the journal's run records (cx-platform-store#151 P3, `J`, v6 logs) ──────

// pack_active_put_run_record frames one run's body as a `J` record onto `buf`
fn pack_active_put_run_record(mut buf []u8, body []u8) {
	at := buf.len
	pack_active_put_u32(mut buf, 1)
	pack_active_put_u32(mut buf, u32(body.len))
	buf << pack_active_run_key
	unsafe { buf.push_many(body.data, body.len) }
	pack_active_put_u32(mut buf, crc32_ieee(buf[at..]))
}

// pack_active_put_run_record_cut — pack_active_put_run_record's record with its body left
// out of `buf`: a cut at its place, and the crc over the record as written
fn pack_active_put_run_record_cut(mut buf []u8, body []u8, mut cuts []AppendCut) {
	at := buf.len
	pack_active_put_u32(mut buf, 1)
	pack_active_put_u32(mut buf, u32(body.len))
	buf << pack_active_run_key
	cuts << AppendCut{
		at:   buf.len
		body: body
	}
	pack_active_put_u32(mut buf, crc32_ieee_more(crc32_ieee(buf[at..]), body))
}

// set_runs_on — the store writes run records: every fresh log is v6 from now on
// (an open log of an older form is brought to v6 by the first run staged)
pub fn (mut b PackObjectBackend) set_runs_on(on bool) {
	b.runs_on = on
}

// set_runs_seal — the seal keeps run records (P5 sets it where its seal turns
// them into run objects)
pub fn (mut b PackObjectBackend) set_runs_seal(on bool) {
	b.runs_seal = on
}

// runs_ok — a store layer may stage runs on this backend: its runs are on and
// its seal keeps them (a seal that does not would drop them with the log)
pub fn (b &PackObjectBackend) runs_ok() bool {
	return b.runs_on && b.runs_seal && !b.keyed
}

// run_stage stages one run's body for the next flush and answers its index
// among the staged runs; good while run_flushes() answers what it answered
// at the stage. A log not in the v6 form is first sealed and reset into it
// (once a store, and never under a background seal of it).
pub fn (mut b PackObjectBackend) run_stage(body []u8) !int {
	if !b.runs_on {
		return error('cxstore: run records are off on this backend')
	}
	if !b.log_v6 {
		// the staged objects stay staged: they reach the v6 log with the run
		b.leadio_settle()!
		if b.active.len() > 0 {
			b.active_write_segment()!
		}
		b.active_reset()!
	}
	b.run_pending << body
	return b.run_pending.len - 1
}

// run_extend appends bytes (whole frames) to staged run `i`
pub fn (mut b PackObjectBackend) run_extend(i int, frames []u8) {
	unsafe { b.run_pending[i].push_many(frames.data, frames.len) }
}

// run_put — staged run `i`'s body is `body` now: the store layer's encoder
// bytes as they grew, handed over again after each frame with no copy (the
// encoder only appends, so the bytes a body already shows are never written
// again)
pub fn (mut b PackObjectBackend) run_put(i int, body []u8) {
	b.run_pending[i] = body
}

// pack_run_free_max, pack_run_free_cap — the written bodies run_publish keeps for run_body:
// how many, and the largest (a page's record is not kept)
const pack_run_free_max = 4
const pack_run_free_cap = 4096

// run_body — an empty buffer of at least `cap` bytes for the next run's body: a body the
// log has written (run_publish kept it), else a new one. The store's lock is held (as for
// run_stage), so one buffer goes to one encoder
// (https://github.com/cx-home/cx-platform-store/issues/213 C2).
pub fn (mut b PackObjectBackend) run_body(cap int) []u8 {
	for b.run_free.len > 0 {
		mut r := b.run_free.pop()
		if r.cap >= cap {
			unsafe {
				r.len = 0
			}
			return r
		}
	}
	return []u8{cap: cap}
}

// run_free_count — the written bodies kept for run_body (a test reads it)
pub fn (b &PackObjectBackend) run_free_count() int {
	return b.run_free.len
}

// run_staged — the body of staged run `i` as it stands
pub fn (b &PackObjectBackend) run_staged(i int) []u8 {
	return b.run_pending[i]
}

// run_take_back — a refused journal batch's staged bytes go
// (https://github.com/cx-home/cx-platform-store/issues/221: an append-all told it failed never
// reaches the log): the staged record whose body starts at `ext` is cut back to its first
// `ext_len` bytes (nil: none), and the staged record whose body starts at `drop` is taken out
// (nil: none), the staged runs after it one index lower. A record is found by its body (its
// index moves when a deferred append's runs are published ahead of it). Every other staged run
// stays (a held single append's, another stream's). Answers the dropped record's log index and
// staged index (-1, -1: none dropped). none, nothing changed: a record is not staged any more
// (a flush wrote it), its length is not `ext_now` / `drop_now` (bytes were added after the
// batch's), or a deferred append (P24X) holds it (its bytes are that append's).
pub fn (mut b PackObjectBackend) run_take_back(ext voidptr, ext_len int, ext_now int, drop voidptr, drop_now int) ?(int, int) {
	held := b.run_deferred()
	mut ie := -1
	mut id := -1
	for k in 0 .. b.run_pending.len {
		p := b.run_pending[k].data
		if ext != unsafe { nil } && p == ext {
			ie = k
		}
		if drop != unsafe { nil } && p == drop {
			id = k
		}
	}
	if (ext != unsafe { nil } && (ie < held || ext_len < 0 || b.run_pending[ie].len != ext_now
		|| ext_len > ext_now)) || (drop != unsafe { nil } && (id < held
		|| b.run_pending[id].len != drop_now)) {
		return none
	}
	if ie >= 0 {
		// the encoder only appends: the record's first ext_len bytes are what it held before
		unsafe {
			b.run_pending[ie].len = ext_len
		}
	}
	if id < 0 {
		return -1, -1
	}
	b.run_pending.delete(id)
	return b.active_runs.len + id, id
}

// run_flushes counts the flushes that wrote staged runs
pub fn (b &PackObjectBackend) run_flushes() u64 {
	return b.run_flushes
}

// run_drop forgets the staged runs (a commit that will not land) — not those
// a deferred append (P24X) already holds: their bytes are its
pub fn (mut b PackObjectBackend) run_drop() {
	keep := if b.leadio == unsafe { nil } { 0 } else { b.leadio.nruns }
	b.run_pending = if keep == 0 { [][]u8{} } else { run_bodies_kept(b.run_pending, 0, keep) }
	b.run_flushes++
}

// run_bodies_kept — staged runs [from, to) in a list of their own, each body
// the same bytes (never `.clone()`: on a [][]u8 it copies every body, and a
// kept body is a journal page's whole record —
// https://github.com/cx-home/cx-platform-store/issues/197)
fn run_bodies_kept(runs [][]u8, from int, to int) [][]u8 {
	mut kept := [][]u8{cap: to - from}
	for i in from .. to {
		kept << runs[i]
	}
	return kept
}

// run_publish — the staged runs reached the log at `base` + their offsets
// run_publish moves the first `n` staged runs into the log's set (at `base` +
// their offsets in the append); runs staged after a deferred append stay staged
fn (mut b PackObjectBackend) run_publish(base i64, rel []i64, n int) {
	for k in 0 .. n {
		r := b.run_pending[k]
		b.active_runs << ActiveLoc{
			off: base + rel[k]
			len: r.len
		}
		b.active_bytes += r.len
		b.run_bytes += r.len
		// its bytes are in the log now and nothing reads them here again (run_blob reads a
		// published run from the log): a body of a laned append's size is kept for run_body
		if r.cap > 0 && r.cap <= pack_run_free_cap && b.run_free.len < pack_run_free_max {
			b.run_free << r
		}
	}
	b.run_pending = if n >= b.run_pending.len {
		[][]u8{}
	} else {
		run_bodies_kept(b.run_pending, n, b.run_pending.len)
	}
	b.run_flushes++
}

// run_count — the run records in the active log
// run_count — the log's run records, a deferred append's (P24X) among them:
// the group-commit leader writes their bytes, the settle publishes them; a
// seal or a rotation counts them as the log's (journal_run_seal.v settles
// before it reads them)
pub fn (b &PackObjectBackend) run_count() int {
	return b.active_runs.len + b.run_deferred()
}

// run_deferred — the staged runs a deferred append (P24X) holds: the first
// `nruns` of run_pending, in log order after the log's published runs
fn (b &PackObjectBackend) run_deferred() int {
	return if b.leadio == unsafe { nil } { 0 } else { b.leadio.nruns }
}

// run_log_base — the log index of the first staged run (run_pending[0]): the
// staged runs follow the log's published ones (a deferred append's first)
pub fn (b &PackObjectBackend) run_log_base() int {
	return b.active_runs.len
}

// run_blob — the body of the log's run record `i` (log order)
pub fn (b &PackObjectBackend) run_blob(i int) ![]u8 {
	// a run not written yet is staged, in log order after the log's own: one whose append is
	// deferred (P24X: its bytes are the ones the append writes), and one whose commit's write
	// failed, held for the next (https://github.com/cx-home/cx-platform-store/issues/220)
	if i >= b.active_runs.len && i - b.active_runs.len < b.run_pending.len {
		return b.run_pending[i - b.active_runs.len].clone()
	}
	if i < 0 || i >= b.active_runs.len {
		return error('cxstore: no run record ${i}')
	}
	l := b.active_runs[i]
	// through the log's held descriptor when it is live, its path matched with no join
	// (cx-platform-store#189: the joined path was about 100 B of a one-frame record's read)
	if b.active_log_held() {
		if d := active_log_pread_fd(b.active_log.fd, l.off, l.len) {
			return d
		}
	}
	return active_log_pread(b.active_path(), l.off, l.len) or {
		return error('cxstore: active log: run record ${i} did not read')
	}
}

// active_log_held — the log's held descriptor is live and on this backend's active log
// (read_fd_on's check, the path compared in place of joined)
fn (b &PackObjectBackend) active_log_held() bool {
	h := &b.active_log
	if h.fd < 0 || held_gen_now() != h.gen {
		return false
	}
	p := h.path
	return p.len == b.dir.len + 1 + pack_active_name.len && p.starts_with(b.dir)
		&& p.ends_with(pack_active_name) && p[b.dir.len] == os.path_separator[0]
}

// log_magic — the magic of the active log on disk ('' when there is none)
pub fn (b &PackObjectBackend) log_magic() string {
	d := active_log_pread(b.active_path(), 0, 8) or { return '' }
	return d.bytestr()
}

// pending_set_reset — the flushed objects leave the dedup set. V's clear()
// keeps the map's arrays at their largest: a bulk flush's set (a journal run
// seal's commit stages every run and list blob of the streams it seals: 15.7 MB
// of arrays kept at 20,000 streams, https://github.com/cx-home/cx-platform-store/issues/151
// P6 gate 6) is let go instead, as flush_buf is past pack_active_keep_buf
fn (mut b PackObjectBackend) pending_set_reset() {
	b.pending_ix = []u32{}
}

// pending_reset — the flushed objects leave the stage. clear() keeps the
// array's block, and the collector scans a block whole, not to its length:
// the staged objects' keys and payloads stayed reachable through it until
// later puts overwrote their slots (a journal run seal's commit: every run
// and list blob of the streams it seals, 14.5 MB at 20,000 streams,
// https://github.com/cx-home/cx-platform-store/issues/151 P6 gate 6). The
// slots are zeroed; a block past pack_pending_scan * 64 slots is let go.
fn (mut b PackObjectBackend) pending_reset() {
	if b.pending.cap > pack_pending_scan * 64 {
		b.pending = []KeyedPayload{}
		return
	}
	unsafe { vmemset(b.pending.data, 0, b.pending.len * int(sizeof(KeyedPayload))) }
	b.pending.clear()
}
