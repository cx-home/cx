module cxstore

import os

// objectstore_pack.v — the PACK-backed ObjectBackend (#76 / #129 spec §2, §7.1).
//
// This is the durable, local-filesystem implementation of the universal object
// seam (ObjectBackend, objectstore.v) using the pack engine (pack.v) as the
// at-rest encoding. It is the point `local-fs × subtree × pack` — what the
// `cxpack://` store URL resolves to (spec §1: "cxpack is not a substrate; it is
// the point local-fs × subtree × pack").
//
// It owns ONLY the content-addressed object layer: put/get/has by content hash,
// segment-pack flushing, compaction, and pack discovery/load. The store-key →
// doc-root manifest (the REFS layer, spec §3) lives one level up in
// store_cxpack.v — objects are immutable and self-named; refs are the mutable
// surface. Keeping the two apart is what lets the same refs layer drive ANY
// ObjectBackend (mem / sqlite / object-per-key / s3 / wire) in later phases.
//
// PERSIST MODEL (incremental, #129-B): put_object stages an object in-memory;
// flush_segment writes everything staged-since-the-last-flush as one new segment
// pack `store-NNNN.cxpack`. So durable work per mutation is O(delta). When
// segments accumulate (should_compact), the refs layer calls write_compacted to
// fold every live object into a single `store.cxpack` and drop the segments.

const pack_compacted_name = 'store.cxpack' // the compacted single pack
const pack_seg_prefix = 'store-' // store-NNNN.cxpack incremental segments
const pack_seg_suffix = '.cxpack'

// pack_compact_segments — fold segments into one pack once this many accrue,
// bounding the open-pack count and the cross-pack index rebuild on load.
pub const pack_compact_segments = 16

// pack_fold_cap_objects — the largest segment a fold writes (cx-platform-store#16).
// A fold holds both source packs and the merged image at once, so an uncapped
// size-tiered fold of a long-lived store ended in folds as large as the store
// itself: a journal's writer peaked at several times its whole pack history in
// memory at every doubling. Past the cap two segments stay separate; the store
// then holds about objects / (cap / 2) capped segments, each held open (mapped)
// and probed through its filter, and a fold's footprint is bounded by the cap
// instead of by the store's history.
pub const pack_fold_cap_objects = 1 << 18

// PackObjectBackend — an ObjectBackend whose at-rest encoding is the pack format
// on a local-filesystem directory. The live packs' own indexes (`packs`) plus
// the staged-but-unwritten buffer (`pending`) make put_object idempotent and
// flushes O(delta).
@[heap]
pub struct PackObjectBackend {
mut:
	cut_stop int // tests: the open stops after this step of a log's cut (cut_step)
	cut_short int // tests: a byte short written of the cut's kept bytes (1) or of its new log (2)
	cut_name_owed bool // the log was cut and renamed, its directory not flushed yet (cut_name_settle)
	dir string
	// keyed (#229): the backend's at-rest mode, fixed at open for the store's
	// whole life. false ⇒ v1 content-addressed packs (put_object, entries
	// self-verify). true ⇒ v2 KEYED packs (put_object_keyed: caller keys, e.g.
	// AEAD envelopes keyed by plaintext hash via EncryptingWrapper). The two
	// never mix within one store: each put surface guards against the other
	// mode, and load_objects hard-errors on a mode↔pack-version mismatch (an
	// encrypted store opened without its key must ERROR, never appear empty).
	keyed bool
	// read_only — the store's open mode. A read-only open writes nothing: what
	// looks like a torn tail of the active log may be a live writer's append in
	// progress, so active_replay reads up to it and leaves the file
	// (https://github.com/cx-home/cx-platform-store/issues/211).
	read_only bool
	// packfd — CX_2037_PACKFD, read at the open (cx-private#2037 LEVERS
	// P10X): the held packs are read by pread through descriptors kept open
	// (open_pack_fd), not mapped; off (=0) maps them as before
	packfd      bool
	pending     []KeyedPayload  // objects staged since the last flush_segment
	pending_ix  []u32           // index + 1 of a staged object by its key, open-addressed, kept only past pack_pending_scan of them (dedup within a flush; no hex name a object, https://github.com/cx-home/cx-platform-store/issues/174)
	// packs — every live pack, held open (mmapped where the platform maps)
	// for lookups (cx-platform-store#15). The durable object index IS the
	// packs' own sorted footer indexes, each fronted by its xor/bloom filter:
	// "is this object durable" and "which pack holds it" are a filter probe
	// plus a binary search per pack (~log(N) packs, #603), with no per-object
	// memory. Before #15 the backend kept two hex-string maps over every
	// object ever written (flushed, obj_where) — built at every open from
	// every pack's index and grown by every flush, the bulk of a long-lived
	// store's heap and of its open time. Refreshed wherever the pack set
	// changes (flush, fold commit, compaction, load, migration stamp); a
	// lookup that misses everywhere refreshes once and retries, so a pack
	// set changed underneath (a fold) is never a false miss.
	packs []PackRef
	// active_log — the active log's held append descriptor (cx-platform-store#17).
	active_log HeldAppend
	// sync_owed — a flush under defer_sync appended to the log without its
	// fsync; the caller takes the descriptor (take_sync_fd) and fsyncs it
	// outside the store's op-lock (#784 S0).
	sync_owed bool
	// rot_fd — a descriptor of the fresh log a rotation created while a sync
	// was owed: its `full` flush is the leader's (take_sync_fd), and it drains
	// the rotated batch with it (seal_rotate)
	rot_fd int = -1
	// spare_gen — the generation of the spare log a seal's worker made for the
	// next rotation (0 none; seal_spare_create, cx-platform-store#60)
	spare_gen u64
	// defer_sync — the group-commit leader's flush: append the log record but
	// leave its fsync to the leader, after the op-lock is released (#784 S0)
	defer_sync bool
	// cx-private#2037 P24X (CX_2037_LEADIO): `leadio_on` — the group-commit
	// leader's flush leaves the log append's write to the leader, after the
	// op-lock is let go (set_leadio); `leadio` — that append, written or not,
	// not yet published (leadio_settle publishes it; every other use of the
	// log settles it first)
	leadio_on bool
	leadio    &LeadIo = unsafe { nil }
	// handed — flushes that handed the staged state to the log (handed(); store#221)
	handed u64
	// dir_scans — how many times discover_packs listed the directory (the
	// put path's no-scan guard reads it, cx-platform-store#16).
	dir_scans u64
	// released — release() closed the held-open set (the owning store's last
	// handle closed); the next lookup reopens it.
	released bool
	// #662 MRU read cache: the last pack the getter opened, held open. A cold
	// walk pages many objects out of the same few packs; open_pack re-reads
	// (or re-maps) the WHOLE file, so per-touch opens dominated cold render
	// and boot costs. One reader per backend; content addressing makes a
	// stale reader (its pack folded away and unlinked underneath) correct-
	// by-content — merely unrefreshed — so invalidation is by path change
	// only, plus the whole-set resets (load_objects / seed_index). Store ops
	// are serialized per MemStore (the op funnel), matching the held-open
	// set's single-writer assumption.
	rd_path string
	rd      PackReader
	// segs — the live segment packs in ascending numeric order, each with its
	// object count. Drives the #603 size-tiered fold (merge a segment into its
	// predecessor when the predecessor is no larger AND the pair is within 2×
	// — see fold_plan), which keeps a store of N objects at ~log(N) segment
	// files with each object re-folded O(log N) times total. #617: folds run
	// OFF the flush turn (fold_plan/fold_perform/fold_commit below), so a fold
	// can commit AFTER newer segments were appended — segment indices may
	// carry gaps, hence explicit (idx, size) pairs instead of a positional
	// array.
	segs []SegInfo
	// next_seg — monotonic next segment-pack number; reset to 0 only by
	// compaction (never reused after a fold frees an index, so an in-flight
	// fold can never collide with a fresh segment file).
	next_seg int
	seg_ver  u64 // the last SegInfo.ver handed out
	// gen — bumped on every whole-set reset (write_compacted*/load_objects).
	// A fold planned under an older generation abandons at commit: its source
	// segments no longer exist (or belong to a different loaded state).
	gen u64
	// cx-private#2037 P21X (CX_2037_OLPROBE, objectstore_pack_olprobe.v):
	// olp_gen — G, bumped at every change of b.packs; olp_readers /
	// olp_closing — the off-lock probers' read section and the changes that
	// wait for it to empty; olp_ans — the answers probers published (under
	// the olp_lk spin lock); olp_take — the ones the leader's flush reads
	olp_gen     u64
	olp_readers u64
	olp_closing u64
	olp_lk      u64
	olp_ans     map[string]OlpAns
	olp_take    map[string]OlpAns
	// their bytes (olp_entry_bytes each; under olp_lk): together at most
	// olp_map_cap (1 MB)
	olp_ans_b  u64
	olp_take_b u64
	// legacy_slot_packs — pack paths observed to still carry v0.15's zero
	// hash-multicodec slots (RULED: CO-1, #974). Filled wherever pack indexes
	// are already being read (load_objects / seed_index_scan), which is also
	// where the reader's per-entry slot walk has just run — so the observation
	// is free. Drained by the first durable write (flush_segment), which
	// stamps those packs forward to 0x0012 in place. Cleared outright by
	// compaction, which replaces every pack in the store.
	legacy_slot_packs []string
	// the ACTIVE LOG (cx-platform-store#11, objectstore_pack_active.v): when
	// active_seal > 0 a flush appends to one log instead of writing a segment,
	// and its objects are held here until the log seals into a segment.
	active_seal int
	// cx-platform-store#17: the log's objects are NOT held in memory — only
	// each one's key and where its payload sits in the log file. A read of a
	// not-yet-sealed object preads it; the seal maps the log and streams the
	// payloads into the segment. (Holding them cost ~340 bytes per object,
	// ~5.6 MB for a full 16,384-object log — the largest steady share of a
	// single writer's heap.)
	active       LogIndex
	active_bytes int
	// runs_dead — bytes of run records the active log file still holds that the
	// store has sealed into run objects (runs_sealed / runs_sealed_prefix);
	// 0 on a fresh, reset or replayed log (cx-platform-store#154 P19b)
	runs_dead i64
	// runs_dead_at — the log's run records an open found its run objects
	// already hold (run_dead_mark, cx-platform-store#154 P19c), ascending:
	// counted in runs_dead and out of active_bytes once, not again when the
	// store seals the log's runs
	runs_dead_at []int
	// the log as the store's WRITE-AHEAD LOG (cx-platform-store#17): a flush
	// appends its refs-layer records to the log beside its objects, under the
	// ONE fsync. active_gen names this log (its v2 header); active_refs holds
	// the refs records it carries that the manifest does NOT yet hold, and
	// active_refs_base counts the ones before them that it does (a checkpoint
	// wrote them). seal_due: the log is full but carries refs, so the store
	// persists them to the manifest before the seal resets the log.
	active_gen       u64
	active_refs      []string
	active_refs_base int
	// active_text_refs — the log on disk is a CXPKLOG2 (or v1) log, so the
	// refs records appended to it stay text until the next reset writes a
	// CXPKLOG3 log (cx-private#784; store.md §10.1).
	active_text_refs bool
	// refs_pack — the buffer a flush packs its refs lines in (put_refs_record;
	// cx-platform-store#60), its capacity reused flush after flush
	refs_pack []u8
	// lin_pack — the buffer a flush packs its lineage acts in (put_lin_record;
	// cx-private#2037 P22X step 4, CX_2037_LEANAPP=1), kept like refs_pack
	lin_pack []u8
	// flush_buf / flush_rel / flush_path — a flush's append buffer, its
	// objects' offsets in it and the log's path (active_flush_rl;
	// cx-platform-store#60): kept, so a put's flush frames its append in
	// memory the backend already holds, not ~1.2 KB of garbage a put. A buffer
	// past pack_active_keep_buf is not kept (a bulk flush's MBs).
	flush_buf  []u8
	flush_rel  []i64
	// flush_cuts — a flush's cut list (its large bodies' places), kept like
	// flush_buf up to pack_active_keep_cuts, its bodies zeroed after each append
	// (https://github.com/cx-home/cx-platform-store/issues/174)
	flush_cuts []AppendCut
	// part_nosync — the flush is a part of a bulk stage: appended unsynced
	// (stage_part_flush)
	part_nosync bool
	// part_through — the part is a seal's run blob (stage_through): its publish does not
	// read the log's bound
	part_through bool
	flush_path string
	flush_dir  string
	// the log's LINEAGE records (cx-platform-store#25; store.md §10.1 "The
	// active log carries the lineage acts"): active_lin holds the act records
	// the store's lineage sidecar does not hold yet, active_lin_base counts the
	// ones before them that it does, and active_lin_off says the log on disk is
	// an older one (v1-v3), which takes no lineage record until the next reset
	// writes a CXPKLOG4 log.
	active_lin      []string
	active_lin_base int
	active_lin_off  bool
	// lin_full — the log on disk is v4: its lineage records are written in
	// the full `L` form (false: a v5 log, compact `C` records; LOG-151 (3))
	lin_full bool
	// cmp_tab — the kept table a compact record's distinct digests are
	// collected in (put_compact_record)
	cmp_tab []u8
	// cx-private#2037 P22X step 3 (CX_2037_LEANAPP=1): the active log's kept records'
	// memory, outside the collector (pack_recarena_2037.v)
	rec_arena RecArena
	seal_due        bool
	// sealing — the full log a background seal is writing into a segment
	// (cx-private#784 lever (2); objectstore_pack_seal.v)
	sealing SealingLog
	// fold_cap — the largest segment (objects) a fold may write; 0 is
	// pack_fold_cap_objects (tests lower it, set_fold_cap).
	fold_cap int
	// log_dev_k — the device the store's logs are on (sync_dev_of + 1 of a log
	// descriptor; 0 until read): cx-private#2037 P32X, log_dev
	log_dev_k u64
	// sync_h — the active log's descriptor the leaders' device flushes share
	// (take_sync_ref; cx-private#2037 P32X), for the open log named by
	// (sync_h_opens, sync_h_dev, sync_h_ino)
	sync_h       &SyncFd = unsafe { nil }
	sync_h_opens u64
	sync_h_dev   u64
	sync_h_ino   u64
	// the journal's RUN records (cx-platform-store#151 P3; objectstore_pack_active.v,
	// `J`): runs_on — the store writes them (a fresh log is then CXPKLOG6);
	// runs_seal — the seal turns them into run objects (P5; until it does, a
	// store layer keeps file:// appends in the classic form, runs_ok);
	// log_v6 — the log on disk takes them; run_pending — the runs staged
	// for the next flush, each a record's body; active_runs — where the log's
	// run records' bodies sit in the file, in log order; run_flushes — counts
	// the flushes that wrote staged runs (a staged run's index is good until
	// it moves)
	runs_on     bool
	runs_seal   bool
	log_v6      bool
	run_pending [][]u8
	// run_free — staged bodies the log has written, kept for the next run's encoder
	// (run_body; https://github.com/cx-home/cx-platform-store/issues/213 C2: a laned append's
	// record was a new buffer an append)
	run_free    [][]u8
	active_runs []ActiveLoc
	// cx-platform-store#212 P1: run_bytes — the bytes of active_runs' records, kept as they
	// change (run_log_bytes is asked at every flush, and the log holds up to 8 MiB of unsealed
	// runs before its first seal); runs_seen_sealed — this log or one before it has run
	// records the store sealed (a seal of this open, or one the open found): from then on a
	// seal is due at every seal bound (store/journal_run_seal.v)
	run_bytes        i64
	runs_seen_sealed bool
	run_flushes u64
	// run_window — the log window of the last run_records reader, kept for the next
	// (https://github.com/cx-home/v/issues/125 V8: made new at every seal, a page's
	// record + 1/8)
	run_window []u8
}

// set_fold_cap sets the fold's segment cap in objects (0 restores the default).
pub fn (mut b PackObjectBackend) set_fold_cap(n int) {
	b.fold_cap = if n < 0 { 0 } else { n }
}

// fold_cap_objects answers the cap a fold respects.
pub fn (b &PackObjectBackend) fold_cap_objects() int {
	return if b.fold_cap > 0 { b.fold_cap } else { pack_fold_cap_objects }
}

// segment_sizes answers each live segment's object count (cx-platform-store#16:
// the fold cap is observable).
pub fn (b &PackObjectBackend) segment_sizes() []int {
	return b.segs.map(it.size)
}

// can_fold answers whether two segments of these sizes may fold: their merge
// stays within the cap.
fn (b &PackObjectBackend) can_fold(a int, c int) bool {
	return a + c <= b.fold_cap_objects()
}

// SegInfo — one live segment pack: its numeric file index and object count.
pub struct SegInfo {
pub:
	idx  int
	size int
	// ver — which write of this index the segment is: a fresh flush and a
	// fold's rewrite of the lower index each take the backend's next ver,
	// so a plan made over a segment that has since been rewritten (by the
	// other fold driver) is told apart from one over the segment as planned
	// (cx-platform-store#11).
	ver u64
}

// open_pack_object_backend opens a pack-backed object store rooted at `dir`. The
// directory is created lazily on the first durable write (flush_segment /
// write_compacted), so opening a read-only / not-yet-written store touches no
// filesystem state.
pub fn open_pack_object_backend(dir string) &PackObjectBackend {
	return &PackObjectBackend{
		dir:        dir
		active_log: HeldAppend{
			reserve: pack_active_reserve
		}
		packfd:     pack_fd_held_switch()
	}
}

// open_pack_object_backend_keyed opens a pack backend in KEYED mode (#229):
// objects are staged via put_object_keyed and flushed as v2 keyed packs. The
// live consumer is the encrypted cxpack store (EncryptingWrapper over this).
pub fn open_pack_object_backend_keyed(dir string) &PackObjectBackend {
	return &PackObjectBackend{
		dir:        dir
		keyed:      true
		active_log: HeldAppend{
			reserve: pack_active_reserve
		}
		packfd:     pack_fd_held_switch()
	}
}

// set_read_only fixes the backend's open mode before its first load.
pub fn (mut b PackObjectBackend) set_read_only(on bool) {
	b.read_only = on
}

// seg_name is the filename of segment N (zero-padded so a lexical sort of the
// directory listing is also numeric order up to 9999 — the #603 size-tiered
// fold keeps the live count at ~log2(objects), far below that).
fn (b &PackObjectBackend) seg_name(n int) string {
	mut s := n.str()
	for s.len < 4 {
		s = '0' + s
	}
	return '${pack_seg_prefix}${s}${pack_seg_suffix}'
}

// pack_seg_index parses the numeric index out of a segment filename, or -1 if the
// name is not a segment pack.
fn pack_seg_index(name string) int {
	if !name.starts_with(pack_seg_prefix) || !name.ends_with(pack_seg_suffix) {
		return -1
	}
	mid := name[pack_seg_prefix.len..name.len - pack_seg_suffix.len]
	if mid == '' {
		return -1
	}
	for c in mid {
		if c < `0` || c > `9` {
			return -1
		}
	}
	return mid.int()
}

// dir_scan_count — the directory listings this backend has made.
pub fn (b &PackObjectBackend) dir_scan_count() u64 {
	return b.dir_scans
}

// discover_packs lists the store's pack files: the compacted `store.cxpack` (if
// present) first, then every `store-NNNN.cxpack` segment in numeric order.
// Returns the absolute paths plus the highest segment index seen (-1 if none).
pub fn (b &PackObjectBackend) discover_packs() ([]string, int) {
	unsafe {
		mut mb := &PackObjectBackend(b)
		mb.dir_scans++
	}
	mut paths := []string{}
	mut max_seg := -1
	if os.exists(os.join_path(b.dir, pack_compacted_name)) {
		paths << os.join_path(b.dir, pack_compacted_name)
	}
	entries := os.ls(b.dir) or { []string{} }
	mut segs := []int{}
	for e in entries {
		idx := pack_seg_index(e)
		if idx >= 0 {
			segs << idx
		}
	}
	segs.sort()
	for idx in segs {
		paths << os.join_path(b.dir, b.seg_name(idx))
		if idx > max_seg {
			max_seg = idx
		}
	}
	return paths, max_seg
}

// ── ObjectBackend surface ─────────────────────────────────────────────────────

// has_object — true iff the object is durable (a live pack or the active log)
// or staged (pending).
pub fn (b &PackObjectBackend) has_object(hash []u8) bool {
	hx := hash.hex()
	return b.pending_has(hash, hx) || b.is_durable(hx, hash)
}

// has_object_held — has_object WITHOUT the refresh-on-miss: staged, the active
// log, a sealing log or a HELD-OPEN pack (is_held_durable). The object wire's
// dedup probe (objects-have, cx-platform-store#59) asks it about every new
// object of a write; is_durable's refresh lists the store directory on each of
// those misses. A miss here that a DIFFERENT process made durable since costs
// the client one more objects-put (a duplicate a later fold drops), never a
// lost or wrong object — the same trade as the put path's probe (#16).
pub fn (b &PackObjectBackend) has_object_held(hash []u8) bool {
	hx := hash.hex()
	return b.pending_has(hash, hx) || b.is_held_durable(hx, hash)
}

// PackRef — one live pack held open for lookups (cx-platform-store#15).
struct PackRef {
	path string
	// the file it is a view of (cx-platform-store#17): reopen_packs keeps a
	// held reader whose path still names the same file, so the footer blocks
	// it has CRC-checked stay checked
	dev  u64
	ino  u64
	size u64
mut:
	rd PackReader
}

fn pack_ref_open(path string, packfd bool) ?PackRef {
	st := os.stat(path) or { return none }
	rd := open_pack_held(path, packfd) or { return none }
	return PackRef{
		path: path
		dev:  st.dev
		ino:  st.inode
		size: st.size
		rd:   rd
	}
}

// open_pack_ref opens a pack for the held-open set: an mmap view where the
// platform maps (its pages are the OS's to keep or drop, so a store's packs
// cost no heap), the whole file read otherwise.
// open_pack_held opens a pack the backend holds open as its index: read by
// pread through a descriptor kept open when the backend's CX_2037_PACKFD is
// on (open_pack_fd), mapped as open_pack_ref maps it otherwise.
fn open_pack_held(path string, packfd bool) !PackReader {
	$if linux || macos {
		// a pack past max_int bytes is read by descriptor whatever the switch
		// says: no reader holds it whole (https://github.com/cx-home/cx-platform-store/issues/223)
		if packfd || os.file_size(path) > u64(max_int) {
			return open_pack_fd(path)
		}
	}
	return open_pack_ref(path)
}

// pack_fd_held_switch — the backend's CX_2037_PACKFD, read at its open
fn pack_fd_held_switch() bool {
	$if linux || macos {
		return pack_fd_switch()
	} $else {
		return false
	}
}

fn open_pack_ref(path string) !PackReader {
	$if linux || macos {
		return open_pack_mapped(path)
	} $else {
		return open_pack(path)
	}
}

// release closes every pack the backend holds open — the owning store's last
// handle closing (cx-platform-store#15). A later lookup reopens the set.
pub fn (mut b PackObjectBackend) release() {
	b.leadio_settle() or {}
	// P22X step 3: the records still kept are copied to the collector, the arenas freed
	b.rec_to_gc()
	// cx-platform-store#154 (a): a closed store keeps no reservation past the log's end
	b.active_log_give_back()
	b.active_log.close()
	b.sync_drop()
	b.drop_cached_reader()
	b.close_packs()
	b.released = true
}

// is_released — release() closed the held set and no lookup has reopened it
// (the owning store's last handle closed; cx-platform-store#225 S2)
pub fn (b &PackObjectBackend) is_released() bool {
	return b.released
}

// ensure_packs reopens a released set before a lookup reads it.
fn (b &PackObjectBackend) ensure_packs() {
	if b.released {
		unsafe {
			mut mb := &PackObjectBackend(b)
			mb.released = false
			mb.reopen_packs()
		}
	}
}

// pack_count — how many live packs the backend holds open as its index.
pub fn (b &PackObjectBackend) pack_count() int {
	b.ensure_packs()
	return b.packs.len
}

// close_packs releases every held-open pack.
fn (mut b PackObjectBackend) close_packs() {
	b.olp_hold()
	for r in b.packs {
		r.rd.close()
	}
	b.packs = []PackRef{}
	b.olp_unhold()
}

// reopen_packs re-reads the live pack set from the directory and holds each
// pack open — called wherever the set changes. A pack that vanished between
// discovery and open (a background fold's cleanup) is skipped: its objects are
// in the pack the fold wrote.
//
// cx-platform-store#17: a pack already held whose path still names the same
// file (device, inode, size — packs are written once, by temp + rename, so a
// rewrite is a new inode) is KEPT, not closed and reopened. Every fold commit
// reopened the whole set, so each held pack's footer blocks were CRC-checked
// again after every fold — the check repeated over the store's whole history
// for each fold, ~5 % of a single writer's thread. A held reader is kept only
// while its file is the one on disk; anything else is opened fresh.
fn (mut b PackObjectBackend) reopen_packs() {
	b.released = false
	b.drop_cached_reader()
	paths, _ := b.discover_packs()
	mut held := map[string]int{}
	for i, r in b.packs {
		held[r.path] = i
	}
	reopen_pause_point() // cx-platform-store#225 S1: test-only (reopen_pause.v)
	mut kept := map[int]bool{}
	mut refs := []PackRef{cap: paths.len}
	for pp in paths {
		if i := held[pp] {
			r := b.packs[i]
			if st := os.stat(pp) {
				if st.dev == r.dev && st.inode == r.ino && st.size == r.size {
					refs << r
					kept[i] = true
					continue
				}
			}
		}
		if r := pack_ref_open(pp, b.packfd) {
			refs << r
		}
	}
	b.olp_hold()
	for i, r in b.packs {
		if i !in kept {
			r.rd.close()
		}
	}
	b.packs = refs
	b.olp_unhold()
}

// packs_have answers whether a held-open pack's index carries `key` (a filter
// probe, then a binary search of the sorted footer index — no payload read).
// The put path asks it about every staged object, and a store past the fold cap
// holds a segment per 262,144 objects, so the key's digest words are read once
// and each held reader is probed in place, never copied (cx-platform-store#17).
fn (b &PackObjectBackend) packs_have(key []u8) bool {
	b.ensure_packs()
	if key.len < 24 {
		for r in b.packs {
			if r.rd.index_has(key) {
				return true
			}
		}
		return false
	}
	w := xor_words(key)
	for i in 0 .. b.packs.len {
		rd := unsafe { &b.packs[i].rd }
		if rd.maybe_has_words(w, key) && rd.index_search(key) {
			return true
		}
	}
	return false
}

// packs_get answers the stored payload under `key` from the held-open packs
// (the reader self-verifies a content-addressed entry; a keyed one is
// CRC-checked), or none.
fn (b &PackObjectBackend) packs_get(key []u8) ?[]u8 {
	b.ensure_packs()
	for r in b.packs {
		if p := r.rd.get(key) {
			return p
		}
	}
	return none
}

// PackGuess — where one held-open, mapped pack would keep the object under a
// key: the pack's file, the stretch of it a footer-index search for the key
// reads (index_guess), and the index's own place and count, by which
// warm_pack_object finds the key's record in that stretch.
pub struct PackGuess {
pub:
	path      string
	at        i64
	n         int
	index_off i64
	count     int
	// the pack names every entry sha2-256 (PackReader.stamped): read with the entry
	stamped bool
	// the held pack's file identity when it is read by pread (CX_2037_PACKFD):
	// the warm read uses its descriptor, and opens nothing (0 otherwise)
	fdev u64
	fino u64
}

// pack_guess_max — the packs a key's guesses name at most: the one that holds
// it and the membership filters' false positives (a fraction of a percent a
// pack)
const pack_guess_max = 4

// held_guesses — for the object under `key`, a PackGuess for each held-open,
// mapped pack whose membership filter does not rule it out (none when the
// object is staged, in the active log, or in no pack). Called under the
// store's lock; it reads the packs' filters and no index or entry byte: those
// are what warm_pack_object brings into the page cache with the lock let go
// (cx-private#2037 W2: on a store of 10 M streams a first touch's index block
// and entry were each a read of the device, made under the lock, one writer
// at a time). The held set is read as it is; a released one is not reopened.
pub fn (b &PackObjectBackend) held_guesses(key []u8) []PackGuess {
	out, _ := b.held_guesses_n(key)
	return out
}

// held_guesses_n — held_guesses, and how many held packs' filters it asked
// (cx-private#2037 P26X: the walk is the cost — 48 packs a call on W2)
pub fn (b &PackObjectBackend) held_guesses_n(key []u8) ([]PackGuess, int) {
	mut out := []PackGuess{}
	mut asked := 0
	if b.released {
		return out, asked
	}
	for r in b.packs {
		if r.rd.map_len == 0 && r.rd.fd < 0 {
			continue
		}
		asked++
		if !r.rd.maybe_has(key) {
			continue
		}
		at, n := r.rd.index_guess(key)
		if n == 0 {
			continue
		}
		out << PackGuess{
			path:      r.path
			at:        at
			n:         n
			index_off: i64(r.rd.index_off)
			count:     int(r.rd.count)
			stamped:   r.rd.stamped
			fdev:      r.rd.fdev
			fino:      r.rd.fino
		}
		if out.len >= pack_guess_max {
			break
		}
	}
	return out, asked
}

// is_durable — the object is in the active log or in a live pack. A miss
// refreshes the held-open set once (a fold or compaction may have replaced
// the packs underneath) before it is believed.
fn (b &PackObjectBackend) is_durable(hx string, key []u8) bool {
	if b.active_has(key) || b.sealing_has(key) || b.packs_have(key) {
		return true
	}
	if b.packs_stale() {
		unsafe {
			mut mb := &PackObjectBackend(b)
			mb.reopen_packs()
		}
		return b.packs_have(key)
	}
	return false
}

// is_held_durable — the object is in the active log or in a HELD-OPEN pack,
// with no refresh: the put path's dedup probe (cx-platform-store#16). Every
// new object is a miss by definition, and is_durable's refresh-on-miss lists
// the store directory (exists + opendir + readdir + close), so a writer paid a
// directory scan per staged object — ~35 % of a journal append's main-thread
// time, all of it system time. Every in-process change of the pack set (flush,
// fold commit, compaction, load, migration stamp) already reopens the held set,
// and a held view of a pack folded away underneath stays readable (its mapping
// outlives the unlink), so the only miss this skips is an object a DIFFERENT
// process made durable since — and staging that one again costs a duplicate
// entry a later fold drops, never a lost or wrong object.
fn (b &PackObjectBackend) is_held_durable(hx string, key []u8) bool {
	return b.active_has(key) || b.sealing_has(key) || b.packs_have(key)
}

// packs_stale — the directory's pack set differs from the held-open one.
fn (b &PackObjectBackend) packs_stale() bool {
	paths, _ := b.discover_packs()
	if paths.len != b.packs.len {
		return true
	}
	for i, pp in paths {
		if b.packs[i].path != pp {
			return true
		}
	}
	return false
}

// get_object resolves an object by content hash, self-verifying it against its
// address (a corrupt/substituted object is rejected as none, never handed back —
// spec §4 universal integrity). Staged objects answer from memory; durable ones
// are read from the packs on disk. This is the cold path for the pack backend:
// an open cxpack session keeps the live object graph in the in-memory sink, so
// get_object is exercised mainly by integrity checks and remote/other backends.
// cached_reader answers an open PackReader for `pp`, reusing the MRU reader
// when the path matches and rotating it otherwise (#662). The receiver is a
// read view; the cache is exactly that — a cache — so the in-place rotation
// is safe under the store's serialized op funnel.
fn (b &PackObjectBackend) cached_reader(pp string) ?&PackReader {
	unsafe {
		mut mb := &PackObjectBackend(b)
		if mb.rd_path != pp {
			if mb.rd_path != '' {
				mb.rd.close()
				mb.rd_path = ''
			}
			nr := open_pack(pp) or { return none }
			mb.rd = nr
			mb.rd_path = pp
		}
		return &mb.rd
	}
}

// drop_cached_reader closes the MRU reader (whole-set resets and teardown).
fn (mut b PackObjectBackend) drop_cached_reader() {
	if b.rd_path != '' {
		b.rd.close()
		b.rd_path = ''
	}
}

// cx-platform-store#174: each self-verify through object_name_is (no digest allocated a read)
pub fn (b &PackObjectBackend) get_object(hash []u8) ?[]u8 {
	if b.pending.len > 0 {
		for p in b.pending {
			if object_name_is(p.blob, hash) {
				return p.blob
			}
		}
	}
	if blob := b.active_get(hash) {
		if !object_name_is(blob, hash) {
			return none
		}
		return blob
	}
	if blob := b.sealing_get(hash) {
		if !object_name_is(blob, hash) {
			return none
		}
		return blob
	}
	// cx-platform-store#15: the held-open packs, then — on a miss — once more
	// over a refreshed set (a fold or compaction may have replaced them).
	payload := b.packs_get_fresh(hash) or { return none }
	if !object_name_is(payload, hash) {
		return none
	}
	return payload
}

// get_object_held is get_object with a durable object read into `held`, a buffer the caller
// reuses for each read: the answer is valid until the next read into `held` and is never the
// caller's to keep; verified against its hash as get_object's
// (https://github.com/cx-home/cx-platform-store/issues/200: a compaction's reads).
pub fn (b &PackObjectBackend) get_object_held(hash []u8, mut held []u8) ?[]u8 {
	return b.get_object_held_in(hash, mut held, false)
}

// get_object_load is get_object_held with an active-log object read into `held` too (a
// document load's wide reads, https://github.com/cx-home/cx-platform-store/issues/174)
pub fn (b &PackObjectBackend) get_object_load(hash []u8, mut held []u8) ?[]u8 {
	return b.get_object_held_in(hash, mut held, true)
}

fn (b &PackObjectBackend) get_object_held_in(hash []u8, mut held []u8, active_held bool) ?[]u8 {
	if b.pending.len > 0 {
		for p in b.pending {
			if object_name_is(p.blob, hash) {
				return p.blob
			}
		}
	}
	if active_held {
		if blob := b.active_get_held(hash, mut held) {
			if !object_name_is(blob, hash) {
				return none
			}
			return blob
		}
	}
	if blob := b.active_get(hash) {
		if !object_name_is(blob, hash) {
			return none
		}
		return blob
	}
	if blob := b.sealing_get(hash) {
		if !object_name_is(blob, hash) {
			return none
		}
		return blob
	}
	b.ensure_packs()
	for r in b.packs {
		if p := r.rd.get_held(hash, mut held) {
			if !object_name_is(p, hash) {
				return none
			}
			return p
		}
	}
	// a fold or compaction may have replaced the packs: get_object's refresh
	return b.get_object(hash)
}

// packs_get_fresh is packs_get with one refresh-and-retry on a miss.
fn (b &PackObjectBackend) packs_get_fresh(key []u8) ?[]u8 {
	pack_reads_note()
	if p := b.packs_get(key) {
		return p
	}
	if b.packs_stale() {
		unsafe {
			mut mb := &PackObjectBackend(b)
			mb.reopen_packs()
		}
		return b.packs_get(key)
	}
	return none
}

// get_object_z answers a durable object the held-open packs keep as the caller's own
// bytes, a zero byte after them in their allocation (PackReader.get_z); none when no pack
// keeps it (an object still staged in memory answers through get_object). It fills no
// cache: https://github.com/cx-home/cx-platform-store/issues/200.
pub fn (b &PackObjectBackend) get_object_z(hash []u8) ?[]u8 {
	pack_reads_note()
	b.ensure_packs()
	for r in b.packs {
		if p := r.rd.get_z(hash) {
			if object_name_is(p, hash) {
				return p
			}
			return none
		}
	}
	if !b.packs_stale() {
		return none
	}
	unsafe {
		mut mb := &PackObjectBackend(b)
		mb.reopen_packs()
	}
	for r in b.packs {
		if p := r.rd.get_z(hash) {
			if object_name_is(p, hash) {
				return p
			}
			return none
		}
	}
	return none
}

// get_object_raw resolves the stored bytes under `key` WITHOUT self-verifying
// them against it (KeyedObjectBackend seam, #229) — on a keyed backend the bytes
// are envelopes that deliberately do not hash to the key. Staged objects answer
// from memory; durable ones from the packs (whose keyed entries are CRC-checked
// by the reader).
pub fn (b &PackObjectBackend) get_object_raw(key []u8) ?[]u8 {
	kx := key.hex()
	if b.pending_has(key, kx) {
		for p in b.pending {
			if compare_bytes(p.key, key) == 0 {
				return p.blob
			}
		}
	}
	if blob := b.active_get(key) {
		return blob
	}
	if blob := b.sealing_get(key) {
		return blob
	}
	return b.packs_get_fresh(key)
}

// pack_pending_scan — the staged objects a lookup scans by key before the
// backend keeps the hex set (cx-platform-store#60 cut 9): a put stages a
// handful, and V's map clones every string key it takes (~65 B a name);
// a bulk flush past this many is looked up by the set.
const pack_pending_scan = 16

// pending_has — `key` (hex `hx`; '' = named only when the set is read) is staged
fn (b &PackObjectBackend) pending_has(key []u8, hx string) bool {
	if b.pending.len > pack_pending_scan {
		return b.pending_find(key) >= 0
	}
	for p in b.pending {
		if compare_bytes(p.key, key) == 0 {
			return true
		}
	}
	return false
}

// pending_add — stage `p` (hex `hx`; '' = named only when the set is kept);
// the set is built once the list passes pack_pending_scan and kept in step after
fn (mut b PackObjectBackend) pending_add(p KeyedPayload, hx string) {
	b.pending << p
	if b.pending.len <= pack_pending_scan {
		return
	}
	if 2 * b.pending.len > b.pending_ix.len {
		b.pending_ix_rebuild()
		return
	}
	b.pending_ix_in(b.pending.len - 1)
}

// pending_reserve makes room in the stage for `extra` more objects at once: a bulk stage
// (persist_objects_from of a large build) grows its list and index once, not by doubling
// (https://github.com/cx-home/cx-platform-store/issues/174)
pub fn (mut b PackObjectBackend) pending_reserve(extra int) {
	if extra <= pack_pending_scan || b.pending.cap - b.pending.len >= extra {
		return
	}
	mut np := []KeyedPayload{cap: b.pending.len + extra}
	np << b.pending
	b.pending = np
	if b.pending.len > pack_pending_scan {
		b.pending_ix_rebuild()
	}
}

@[direct_array_access; inline]
fn pending_slot0(key []u8) u32 {
	if key.len >= 4 {
		return (u32(key[0]) << 24) | (u32(key[1]) << 16) | (u32(key[2]) << 8) | u32(key[3])
	}
	mut h := u32(2166136261)
	for c in key {
		h = (h ^ u32(c)) * 16777619
	}
	return h
}

// pending_find — the index of the staged object keyed `key` through pending_ix, or -1
@[direct_array_access]
fn (b &PackObjectBackend) pending_find(key []u8) int {
	if b.pending_ix.len == 0 {
		return -1
	}
	mask := u32(b.pending_ix.len - 1)
	mut j := pending_slot0(key) & mask
	for {
		v := b.pending_ix[j]
		if v == 0 {
			return -1
		}
		if compare_bytes(b.pending[int(v - 1)].key, key) == 0 {
			return int(v - 1)
		}
		j = (j + 1) & mask
	}
	return -1
}

@[direct_array_access]
fn (mut b PackObjectBackend) pending_ix_in(i int) {
	mask := u32(b.pending_ix.len - 1)
	mut j := pending_slot0(b.pending[i].key) & mask
	for b.pending_ix[j] != 0 {
		j = (j + 1) & mask
	}
	b.pending_ix[j] = u32(i + 1)
}

// pending_ix_rebuild — the index over every staged object, at least twice their count (or
// twice the list's room, when a bulk stage reserved it: one index for the whole stage)
fn (mut b PackObjectBackend) pending_ix_rebuild() {
	want := if b.pending.cap > b.pending.len { b.pending.cap } else { b.pending.len }
	mut n := 64
	for n < 2 * want + 2 {
		n *= 2
	}
	b.pending_ix = []u32{len: n}
	for i in 0 .. b.pending.len {
		b.pending_ix_in(i)
	}
}

// put_object stages a content-addressed object. Idempotent: an object already
// durable or already staged is a no-op (content-addressed dedup). The object is
// not durable until flush_segment.
pub fn (mut b PackObjectBackend) put_object(payload []u8) ![]u8 {
	if b.keyed {
		return error('keyed pack backend: use put_object_keyed (content-addressed put would mix modes)')
	}
	h := object_name(payload)
	// no hex here (cx-platform-store#60 cut 10): a put's handful of staged
	// objects is scanned by key; the name is made only for a bulk flush's set
	if b.pending_has(h, '') || b.is_held_durable('', h) {
		return h
	}
	b.pending_add(KeyedPayload{
		key:  h
		blob: payload
	}, '')
	return h
}

// put_named stages a content-addressed object whose name the caller already
// computed with object_name (an ObjectSink key, hex) — put_object without the
// second sha256 (cx-platform-store#17). Only for in-process names: a name from
// outside the process goes through put_object.
pub fn (mut b PackObjectBackend) put_named(hx string, payload []u8) ![]u8 {
	if b.keyed {
		return error('keyed pack backend: use put_object_keyed (content-addressed put would mix modes)')
	}
	h := hex_to_bytes_named(hx)!
	if b.pending_has(h, hx) || b.put_durable(hx, h) {
		return h
	}
	b.pending_add(KeyedPayload{
		key:  h
		blob: payload
	}, hx)
	return h
}

// put_digest stages a content-addressed object whose name the caller already
// holds as both the object_name digest and its hex — put_named without the
// hex decode (cx-platform-store#60: a flush stages each alias name its delta
// just named). Only for in-process names: a name from outside the process
// goes through put_object.
pub fn (mut b PackObjectBackend) put_digest(h []u8, hx string, payload []u8) ![]u8 {
	if b.keyed {
		return error('keyed pack backend: use put_object_keyed (content-addressed put would mix modes)')
	}
	if b.pending_has(h, hx) || b.put_durable(hx, h) {
		return h
	}
	b.pending_add(KeyedPayload{
		key:  h
		blob: payload
	}, hx)
	return h
}

fn hex_to_bytes_named(hx string) ![]u8 {
	if hx.len % 2 != 0 {
		return error('cxstore: object name ${hx} is not hex')
	}
	// cx-private#2037 P32X: one nibble value per byte read, no result per
	// nibble (every staged object's name is decoded on the append's flush)
	mut out := []u8{len: hx.len / 2}
	for i in 0 .. out.len {
		hi := hex_nibble_val(hx[2 * i])
		lo := hex_nibble_val(hx[2 * i + 1])
		if hi > 15 || lo > 15 {
			return error('cxstore: bad hex digit')
		}
		out[i] = (hi << 4) | lo
	}
	return out
}

// hex_nibble_val — a hex digit's value, or 255 for any other byte
@[inline]
fn hex_nibble_val(c u8) u8 {
	if c >= `0` && c <= `9` {
		return c - `0`
	}
	if c >= `a` && c <= `f` {
		return c - `a` + 10
	}
	if c >= `A` && c <= `F` {
		return c - `A` + 10
	}
	return 255
}

fn hex_nibble(c u8) !u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { error('cxstore: bad hex digit') }
	}
}

// put_object_keyed stages caller-keyed bytes (KeyedObjectBackend seam, #229).
// Idempotent per key. Only valid on a keyed backend — the modes never mix
// within one store.
pub fn (mut b PackObjectBackend) put_object_keyed(key []u8, blob []u8) ! {
	if !b.keyed {
		return error('non-keyed pack backend: use put_object (keyed put would mix modes)')
	}
	kx := key.hex()
	if b.pending_has(key, kx) || b.is_held_durable(kx, key) {
		return
	}
	b.pending_add(KeyedPayload{
		key:  key.clone()
		blob: blob
	}, kx)
}

// object_count — distinct objects the backend holds (durable + staged).
pub fn (b &PackObjectBackend) object_count() int {
	b.ensure_packs()
	mut seen := map[string]bool{}
	for r in b.packs {
		for h in r.rd.hashes() {
			seen[h.hex()] = true
		}
	}
	// a hash-mode log whose keys cannot be read counts its entries, each an object no
	// held pack had when it was staged (cx-platform-store#212 P2)
	mut more := 0
	if ks := b.active.hex_keys(b.active_src()) {
		for k in ks {
			seen[k] = true
		}
	} else {
		more += b.active.len()
	}
	if ks := b.sealing.idx.hex_keys(b.sealing_src()) {
		for k in ks {
			seen[k] = true
		}
	} else {
		more += b.sealing.idx.len()
	}
	for p in b.pending {
		seen[p.key.hex()] = true
	}
	return seen.len + more
}

// located_count — objects with a known pack location (#662 regression guard:
// the demand-paged getter must never fall back to directory-scan-per-touch,
// so every durable object is located by a held-open pack's index, #15).
pub fn (b &PackObjectBackend) located_count() int {
	b.ensure_packs()
	// every durable object is located by a held-open pack's index or the
	// active log's set (cx-platform-store#15, #11) — the durable count.
	mut seen := map[string]bool{}
	for r in b.packs {
		for h in r.rd.hashes() {
			seen[h.hex()] = true
		}
	}
	// a hash-mode log whose keys cannot be read counts its entries, each an object no
	// held pack had when it was staged (cx-platform-store#212 P2)
	mut more := 0
	if ks := b.active.hex_keys(b.active_src()) {
		for k in ks {
			seen[k] = true
		}
	} else {
		more += b.active.len()
	}
	if ks := b.sealing.idx.hex_keys(b.sealing_src()) {
		for k in ks {
			seen[k] = true
		}
	} else {
		more += b.sealing.idx.len()
	}
	return seen.len + more
}

// ── Pack-specific durability operations (driven by the refs layer) ────────────

// pending_count — staged-but-not-yet-flushed objects (for the refs layer to know
// whether a flush will write a segment).
pub fn (b &PackObjectBackend) pending_count() int {
	return b.pending.len
}

// segment_count — the number the NEXT segment pack will be written under
// (monotonic since the last compaction; NOT the live file count once folds
// have retired segments — see live_segments).
pub fn (b &PackObjectBackend) segment_count() int {
	return b.next_seg
}

// live_segments — how many segment packs currently exist on disk.
pub fn (b &PackObjectBackend) live_segments() int {
	return b.segs.len
}

// should_compact — true once enough segment packs have accrued to fold them
// back. With the #603 size-tiered segment fold keeping the live count at
// ~log2(objects), this fires only when tiering alone cannot contain growth —
// full compaction (an O(live) rewrite) is otherwise driven by the refs layer's
// garbage heuristic, never by routine appends. #617: never fires while folds
// are PENDING — a backlog from deferred (background) folding will shrink the
// count on its own; only a genuine 16-tier tower (invariant satisfied and
// still ≥ the threshold) compacts.
pub fn (b &PackObjectBackend) should_compact() bool {
	if b.fold_pending() {
		return false
	}
	// cx-platform-store#16: a segment past half the fold cap is final — it
	// never folds again, so it is no tier of a tower; only the segments that
	// can still fold count toward the compaction backstop (a long-lived store
	// holds a capped segment per cap/2 objects, and counting those would turn
	// every flush past the 16th into an O(live) compaction).
	half := b.fold_cap_objects() / 2
	mut n := 0
	for sg in b.segs {
		if sg.size <= half {
			n++
		}
	}
	return n >= pack_compact_segments
}

// stamp_legacy_hash_slots migrates every observed v0.15-era pack forward,
// rewriting its zero hash-multicodec slots to sha2-256 (0x0012) in place
// (RULED: CO-1, #974 — see stamp_pack_hash_slots in pack.v for why in-place
// is sound: the slot is covered by no CRC, hash, or signature).
//
// No-op — and no syscall — for a store with nothing to migrate, which is
// every store this engine has ever written; the work is bounded by what the
// index walk at open actually saw. A path that has since been folded or
// compacted away is skipped, not an error: its objects were rewritten into a
// current-format pack, which is the migration by another route.
//
// legacy_slot_packs is drained BEFORE the stamping so a mid-migration error
// cannot make the next write retry a pack that already succeeded; the
// migration is idempotent regardless, since a stamped slot simply no longer
// matches the zero the walk looks for.
pub fn (mut b PackObjectBackend) stamp_legacy_hash_slots() ! {
	if b.legacy_slot_packs.len == 0 {
		return
	}
	paths := b.legacy_slot_packs.clone()
	b.legacy_slot_packs = []string{}
	// The MRU reader (#662) may hold an mmap VIEW of a file about to be
	// rewritten. The bytes it would see are the correct ones either way, but
	// the reader is a cache and dropping it keeps the rule "a pack image is
	// never mutated under an open view" intact.
	b.drop_cached_reader()
	b.close_packs()
	for pp in paths {
		if !os.exists(pp) {
			continue
		}
		stamp_pack_hash_slots(pp) or {
			b.reopen_packs()
			return error('cxpack: hash-multicodec migration of ${pp} failed: ${err.msg()}')
		}
	}
	b.reopen_packs()
}

// flush_segment writes everything staged since the last flush as one new segment
// pack and marks those objects durable. Written BEFORE the refs layer records
// them, so a crash between the two leaves unreferenced objects (reclaimed at
// compaction), never a dangling ref. No-op when nothing is staged.
//
// #617: flush_segment does NOT fold — the #603 size-tiered fold is amortization
// work, not durability, and folding a large tier inline put a 69–720ms tail on
// a live publisher's receipt. The CALLER drives folds after the flush: either
// synchronously via fold_drain (single-threaded stores) or asynchronously via
// fold_plan / fold_perform / fold_commit (perform runs with no store lock held).
pub fn (mut b PackObjectBackend) flush_segment() ! {
	b.leadio_settle()!
	if b.pending.len == 0 {
		return
	}
	// RULED: CO-1 (#974) — this is the store's FIRST WRITE seam, so it is
	// where a v0.15-era store stops being one. Stamping before the segment
	// lands keeps the invariant "a store that has been written to since
	// v0.16 carries no zero slots" true at every observable point.
	b.stamp_legacy_hash_slots()!
	// cx-platform-store#17: a log held open on this directory proves it exists
	// (no stat + access per flush).
	if !b.active_log.is_open_on(b.active_path()) {
		os.mkdir_all(b.dir)!
	}
	if b.active_seal > 0 {
		return b.active_flush()
	}
	b.write_segment_of(b.pending)!
	b.pending = []KeyedPayload{}
	b.pending_ix = []u32{}
}

// write_segment_of writes `entries` as the next segment pack (temp sibling,
// fsynced, atomic rename) and records them durable there — a flush's delta, or
// a sealed active log's whole set.
fn (mut b PackObjectBackend) write_segment_of(entries []KeyedPayload) ! {
	mut keys := [][]u8{cap: entries.len}
	mut blobs := [][]u8{cap: entries.len}
	for e in entries {
		keys << e.key
		blobs << e.blob
	}
	mut src := PackBlobsHeld{
		blobs: blobs
	}
	b.write_segment_src(keys, mut src)!
}

// write_segment_src — write_segment_of with entry i's bytes read from `src`, one at a time
// (active_write_segment reads the log through a window: cx-platform-store#197)
fn (mut b PackObjectBackend) write_segment_src(keys [][]u8, mut src PackBlobs) ! {
	seg := os.join_path(b.dir, b.seg_name(b.next_seg))
	// #624: never expose a torn pack at a segment's final name — a kill
	// mid-write must leave either no segment or a whole one. Write to a temp
	// sibling (fsynced inside the pack writer) and install by atomic rename;
	// a stray .tmp from a crash is invisible to discovery (the name filter
	// requires the .cxpack suffix) and is overwritten by the next flush.
	tmp := seg + '.tmp'
	if b.keyed {
		for k in keys {
			if k.len != 32 {
				return error('cxstore: keyed pack entry key must be 32 bytes (got ${k.len})')
			}
		}
	}
	_ := write_pack_entries_src(tmp, keys, mut src, false, pack_filter_kind_xor, b.keyed,
		false)!
	os.mv(tmp, seg) or {
		os.rm(tmp) or {}
		return error('cxstore: segment install rename failed: ${err.msg()}')
	}
	// cx-platform-store#15: the new segment joins the held-open set — its
	// index is where its objects are durable from now on.
	if r := pack_ref_open(seg, b.packfd) {
		b.olp_hold()
		b.packs << r
		b.olp_unhold()
	} else {
		b.reopen_packs()
	}
	b.seg_ver++
	b.segs << SegInfo{
		idx:  b.next_seg
		size: keys.len
		ver:  b.seg_ver
	}
	b.next_seg++
	b.renew_held()
}

// ── #603/#617 size-tiered segment folding ─────────────────────────────────────
//
// The fold merges two adjacent segment packs into one (at the lower index) — an
// OBJECT-layer fold: no reachability walk, no manifest rewrite, no main-pack
// touch; cost is O(the two segments), which the size-tier invariant keeps
// geometric. It is split into three primitives so the EXPENSIVE part (reading
// two packs, writing + fsyncing the merged one) can run without the store's
// op-lock held (#617 — off the publish turn), while the state transitions stay
// serialized:
//
//   fold_plan    (lock held)  — pick the pair, snapshot paths + generation
//   fold_perform (NO lock)    — pure file I/O; touches no backend state; the
//                               source segments are immutable once written and
//                               only ever removed under the lock
//   fold_commit  (lock held)  — install by atomic rename iff the generation
//                               still matches; otherwise abandon (a compaction
//                               or reload reset the segment set meanwhile)
//
// Crash-safe at every step: the merged pack lands at a temp sibling first, and
// a crash before the newer segment's removal leaves its objects present in
// BOTH packs — content-addressed load dedups them, and the next fold
// re-collapses the pair.

// FoldPlan — a scheduled merge of two adjacent segment packs, pinned to the
// backend generation it was planned under.
pub struct FoldPlan {
pub:
	gen     u64
	lo_idx  int
	hi_idx  int
	lo_ver  u64
	hi_ver  u64
	lo_path string
	hi_path string
	tmp     string
	keyed   bool
	// packfd — the backend's CX_2037_PACKFD: the fold reads its two sources
	// by pread (open_pack_held), not through mappings
	packfd bool
}

// fold_plan picks the next due fold: the SMALLEST pair of segments — any two,
// not necessarily neighbors; segments are content-addressed object sets with
// no ordering semantics — whose sizes are within a factor of two of each
// other, or none when every pair is more lopsided than that.
//
// The pairing rule is what keeps folding amortized regardless of arrival
// order (#617): every fold grows each copied object's segment by ≥1.5×
// (merged = a+b with a ≤ b ≤ 2a ⇒ merged ≥ 1.5b), so any object is copied
// O(log N) times total. Bare positional carry (`prev <= cur` on neighbors)
// broke both ways under deferred folding: it licensed O(big) rewrites for
// O(1) gains when a small segment sat below a huge newer merge (measured:
// ~10k-object folds absorbing ~65 each, every batch), and with a ratio guard
// alone the small tiers STRANDED behind big neighbors until the count hit the
// full-compaction backstop on a live flush turn. Size-sorted pairing lets the
// small tiers of a mixed flow (per-event flushes interleaved with batch
// segments) ladder up geometrically among themselves until they earn a merge
// with the big tier — the live count stays ~log(N) with no compaction debt.
// fold_plans — up to `max` DISJOINT due folds, smallest tier first: the
// segments bucketed by size tier (floor(log2(size))), each tier's members
// paired off two at a time. A worker plans a batch in one lock round and
// commits it in one more, so a writer flushing back to back cannot starve it
// one pair per round (cx-platform-store#11). O(S) per batch.
pub fn (b &PackObjectBackend) fold_plans(max int) []FoldPlan {
	mut out := []FoldPlan{}
	if b.segs.len < 2 || max < 1 {
		return out
	}
	mut tiers := map[int][]SegInfo{}
	mut lo_t := 1 << 30
	mut hi_t := -1
	for sg in b.segs {
		t := pack_size_tier(sg.size)
		mut l := tiers[t] or { []SegInfo{} }
		l << sg
		tiers[t] = l
		if t < lo_t {
			lo_t = t
		}
		if t > hi_t {
			hi_t = t
		}
	}
	for t in lo_t .. hi_t + 1 {
		l := tiers[t] or { continue }
		mut k := 0
		for k + 1 < l.len {
			if !b.can_fold(l[k].size, l[k + 1].size) {
				k++ // a capped pair: never folds (cx-platform-store#16)
				continue
			}
			out << b.fold_plan_of(l[k].idx, l[k + 1].idx)
			if out.len >= max {
				return out
			}
			k += 2
		}
	}
	return out
}

pub fn (b &PackObjectBackend) fold_plan() ?FoldPlan {
	if b.segs.len < 2 {
		return none
	}
	// cx-platform-store#11: with many segments, find a mergeable pair in ONE
	// pass by size tier (floor(log2(size))): two segments in one tier are
	// within a factor of two, which is the fold criterion. The sort below is
	// O(S log S) with an allocation, and it ran on EVERY flush (fold_pending)
	// — once segments outran the worker, each flush paid for every segment
	// the backlog held, and a load of N records cost O(N^2).
	if b.segs.len > pack_fold_tier_scan_min {
		// the SMALLEST tier holding two segments: folding small first is the
		// binary counter's order, so an object is rewritten O(log N) times;
		// folding whichever pair is met first rewrote the big ones per flush.
		mut first_of_tier := map[int]int{}
		mut best_tier := -1
		mut best_a := 0
		mut best_b := 0
		for i, sg in b.segs {
			t := pack_size_tier(sg.size)
			if j := first_of_tier[t] {
				if !b.can_fold(b.segs[j].size, sg.size) {
					continue // the tier is past the cap (cx-platform-store#16)
				}
				if best_tier < 0 || t < best_tier {
					best_tier = t
					best_a = b.segs[j].idx
					best_b = sg.idx
				}
			} else {
				first_of_tier[t] = i
			}
		}
		if best_tier >= 0 {
			return b.fold_plan_of(best_a, best_b)
		}
	}
	mut by_size := b.segs.clone()
	by_size.sort(a.size < b.size)
	for j in 0 .. by_size.len - 1 {
		if by_size[j].size * 2 >= by_size[j + 1].size
			&& b.can_fold(by_size[j].size, by_size[j + 1].size) {
			return b.fold_plan_of(by_size[j].idx, by_size[j + 1].idx)
		}
	}
	return none
}

// pack_fold_tier_scan_min — above this many segments fold_plan scans by size
// tier in one pass rather than sorting (cx-platform-store#11).
const pack_fold_tier_scan_min = 32

fn pack_size_tier(size int) int {
	mut t := 0
	mut n := if size < 1 { 1 } else { size }
	for n > 1 {
		n >>= 1
		t++
	}
	return t
}

fn (b &PackObjectBackend) fold_plan_of(a int, c int) FoldPlan {
	mut lo := a
	mut hi := c
	if lo > hi {
		lo, hi = hi, lo
	}
	lo_path := os.join_path(b.dir, b.seg_name(lo))
	mut lo_ver := u64(0)
	mut hi_ver := u64(0)
	for s in b.segs {
		if s.idx == lo {
			lo_ver = s.ver
		} else if s.idx == hi {
			hi_ver = s.ver
		}
	}
	return FoldPlan{
		packfd:  b.packfd
		gen:     b.gen
		lo_idx:  lo
		hi_idx:  hi
		lo_ver:  lo_ver
		hi_ver:  hi_ver
		lo_path: lo_path
		hi_path: os.join_path(b.dir, b.seg_name(hi))
		// distinct from flush_segment's '.tmp' — a fold must never
		// collide with a fresh segment landing at the same index
		// after a compaction reset abandons this plan.
		// and distinct per (lo, hi, their vers): two plans over different
		// pairs sharing a lower index never write one temp file
		// (cx-platform-store#11).
		tmp:   lo_path + '.fold-tmp-${hi}-${lo_ver}-${hi_ver}'
		keyed: b.keyed
	}
}

// fold_pending — true when at least one fold is due (the tier invariant is
// violated somewhere).
pub fn (b &PackObjectBackend) fold_pending() bool {
	return b.fold_due()
}

// fold_due — whether fold_plan would answer a plan, without making one
// (cx-private#2037 P32X: should_compact asks it on every append's flush; the
// plan's clone + sort and its three path strings were 1.4 % of a 1-writer
// append). Up to pack_fold_tier_scan_min segments the sorted-neighbour rule
// is read off the sizes alone: a size held twice is a neighbour pair of
// itself, and each distinct size neighbours the next larger one. Past it the
// tier scan answers as before.
pub fn (b &PackObjectBackend) fold_due() bool {
	n := b.segs.len
	if n < 2 {
		return false
	}
	if n > pack_fold_tier_scan_min {
		if _ := b.fold_plan() {
			return true
		}
		return false
	}
	cap := b.fold_cap_objects()
	for i in 0 .. n {
		v := b.segs[i].size
		mut w := max_int
		mut dup := false
		for k in 0 .. n {
			if k == i {
				continue
			}
			s := b.segs[k].size
			if s == v {
				dup = true
			} else if s > v && s < w {
				w = s
			}
		}
		if dup && v + v <= cap {
			return true
		}
		if w != max_int && v * 2 >= w && v + w <= cap {
			return true
		}
	}
	return false
}

// generation — the backend's current segment-set generation (see FoldPlan.gen).
pub fn (b &PackObjectBackend) generation() u64 {
	return b.gen
}

// fold_perform executes a planned fold's file I/O: read both source packs,
// dedup by key, write the merged pack (fsynced) to the plan's temp path.
// Deliberately a FREE FUNCTION touching no backend state, so it is safe to run
// with no store lock held: the source segments are immutable once written and
// are only removed under the lock (by fold_commit or a compaction — after
// which fold_commit abandons this plan by generation). Returns the merged
// object count for fold_commit's bookkeeping.
pub fn fold_perform(plan FoldPlan) !int {
	// cx-platform-store#16: the sources are MAPPED (open_pack_ref), not read
	// whole into the heap, and stay open until the merged pack is written.
	// cx-platform-store#17: the merge streams — the two sorted footer
	// indexes are merged in key order and each payload goes from its source's
	// pages to the staging buffer (write_pack_merge); the fold holds the
	// merged footer and nothing per object besides. A key in both sources is
	// the lower segment's, as before.
	mut readers := []PackReader{}
	defer {
		for r in readers {
			r.close()
		}
	}
	for pp in [plan.lo_path, plan.hi_path] {
		reader := open_pack_held(pp, plan.packfd) or {
			return error('cxpack segment ${pp} unreadable during fold: ${err.msg()}')
		}
		readers << reader
		if !reader.fchk(reader.index_off, int(reader.count) * 44) {
			return error('cxpack ${pp}: footer index is corrupt (a block fails its CRC-32)')
		}
	}
	return write_pack_merge(plan.tmp, readers, pack_filter_kind_xor, plan.keyed)!
}

// FoldScratch — cx-private#2037 P28X M5 (CX_2037_FOLDLEAN=1): the buffers a
// fold driver holds across its folds — the staging buffer, the merged footer,
// the one entry read through a held pack's descriptor, a footer block, the
// sources' record windows and the membership filter's build arrays — so a
// fold allocates nothing per object (W2: a fold of N objects allocated
// ~1.2 KB an object, two fresh entry copies of each among it).
pub struct FoldScratch {
mut:
	stage    []u8
	footer   []u8
	entry    []u8
	blk      []u8
	curs     []PackRecCur
	unpacked []u8
	scratch  []u8
	xcount   []u32
	xorh     []u64
	xslot    []u32
	xhash    []u64
	xqueue   []u32
	xfps     []u8
}

// fold_lean_switch — CX_2037_FOLDLEAN (default on, the landing default; =0 off)
pub fn fold_lean_switch() bool {
	return os.getenv('CX_2037_FOLDLEAN') != '0'
}

// fold_perform_held is fold_perform through a driver's held FoldScratch
pub fn fold_perform_held(plan FoldPlan, mut sc FoldScratch) !int {
	if !fold_lean_switch() {
		return fold_perform(plan)
	}
	mut readers := []PackReader{cap: 2}
	defer {
		for r in readers {
			r.close()
		}
	}
	for pp in [plan.lo_path, plan.hi_path]! {
		reader := open_pack_held(pp, plan.packfd) or {
			return error('cxpack segment ${pp} unreadable during fold: ${err.msg()}')
		}
		readers << reader
		if !reader.fchk_held(reader.index_off, int(reader.count) * 44, mut sc.blk) {
			return error('cxpack ${pp}: footer index is corrupt (a block fails its CRC-32)')
		}
	}
	n := write_pack_merge_held(plan.tmp, readers, pack_filter_kind_xor, plan.keyed, true, mut sc)!
	fold_held_note(sc)
	return n
}

// fold_plan_live — are the plan's two sources still the segments it was made
// over (same generation, both present, neither rewritten since)? A fold whose
// perform failed because a source vanished is stale, not broken, when this
// answers false: the other fold driver folded that segment first
// (cx-platform-store#11).
pub fn (b &PackObjectBackend) fold_plan_live(plan FoldPlan) bool {
	if plan.gen != b.gen {
		return false
	}
	mut lo := false
	mut hi := false
	for s in b.segs {
		if s.idx == plan.lo_idx && s.ver == plan.lo_ver {
			lo = true
		} else if s.idx == plan.hi_idx && s.ver == plan.hi_ver {
			hi = true
		}
	}
	return lo && hi
}

// fold_commit installs a performed fold: atomic rename of the merged pack over
// the lower-indexed segment, removal of the higher one, and the segs
// bookkeeping. Returns false (abandoning the merged temp) when the plan's
// generation no longer matches — a compaction or reload replaced the whole
// segment set while the I/O ran, so the plan's sources are gone or belong to
// a different state. The both-present re-check is belt-and-braces: with one
// fold driver at a time and appends only ever appending, a same-generation
// plan's segments are still live.
pub fn (mut b PackObjectBackend) fold_commit(plan FoldPlan, merged int) !bool {
	if plan.gen != b.gen {
		os.rm(plan.tmp) or {}
		return false
	}
	mut lo_pos := -1
	mut hi_pos := -1
	for i, s in b.segs {
		if s.idx == plan.lo_idx && s.ver == plan.lo_ver {
			lo_pos = i
		} else if s.idx == plan.hi_idx && s.ver == plan.hi_ver {
			hi_pos = i
		}
	}
	// a source gone, or REWRITTEN since the plan (the other fold driver
	// folded it with a third segment): the merged temp is stale — abandon.
	if lo_pos < 0 || hi_pos < 0 {
		os.rm(plan.tmp) or {}
		return false
	}
	os.mv(plan.tmp, plan.lo_path) or {
		os.rm(plan.tmp) or {}
		return error('cxpack segment fold rename failed: ${err.msg()}')
	}
	os.rm(plan.hi_path) or {} // tolerated: duplicates dedup on load, next fold re-collapses
	b.seg_ver++
	b.segs[lo_pos] = SegInfo{
		idx:  plan.lo_idx
		size: merged
		ver:  b.seg_ver
	}
	b.segs.delete(hi_pos)
	// https://github.com/cx-home/cx-platform-store/issues/225 S2: a fold
	// worker that outlived its store's final close commits on a RELEASED
	// backend — the rename and the segs bookkeeping stand, but the set is not
	// reopened (reopen_packs would clear `released` and hold every pack of a
	// closed store open with nothing left to close them); the next
	// ensure_packs rediscovers it from the directory
	if b.released {
		return true
	}
	b.reopen_packs()
	b.renew_held()
	return true
}

// renew_held renews every held-open pack's mapping (cx-platform-store#58,
// store.md §10.1 Resident memory) — at each new segment and each fold, so the
// pages the put path's dedup probes faulted in since (each pack's footer index
// and fingerprints, ~44 bytes an object) leave the resident set and what stays
// is what was read since the last segment. A held pack otherwise kept every
// footer page any probe had touched: 83 MB of the daemon's 183 MB after
// cx-platform-reference#22's 1,000,000-document load. The store also renews
// them after a burst of reads has ended (cx-platform-store#88, store_read_release).
pub fn (mut b PackObjectBackend) renew_held() {
	$if linux || macos {
		for r in b.packs {
			r.rd.renew(r.path)
		}
	}
}

// fold_drain runs every due fold to completion synchronously — the inline
// driver for single-threaded stores (no op-lock to coordinate a worker with),
// producing exactly the pre-#617 cascade.
pub fn (mut b PackObjectBackend) fold_drain() ! {
	mut sc := FoldScratch{}
	for {
		plan := b.fold_plan() or { return }
		merged := fold_perform_held(plan, mut sc)!
		b.fold_commit(plan, merged)!
	}
}

// write_compacted folds the given live objects into a single `store.cxpack`,
// deletes every accumulated segment pack, and resets the durable watermark to
// exactly `payloads`. The caller (refs layer) supplies the reachable object set
// (GC is a refs-level concern — it depends on the live roots, which objects do
// not know about). Resets seg_count to 0. The new pack is written to a temp
// sibling and installed by atomic rename (#302): the live `store.cxpack` is
// NEVER opened for write in place, so a crash (or any failure) mid-compaction
// leaves the previous pack whole — the segments are dropped only after the
// rename.
pub fn (mut b PackObjectBackend) write_compacted(payloads [][]u8) ! {
	mut keys := [][]u8{cap: payloads.len}
	for p in payloads {
		keys << object_name(p)
	}
	mut src := PackBlobsHeld{
		blobs: payloads
	}
	b.write_compacted_src(keys, mut src)!
}

// PackBlobsGet — a compaction's entries read one at a time: keys[i] for i < nget through
// the getter (the store's packs, log and sink, which stay whole until the new pack is
// renamed in), the rest from `extra` (https://github.com/cx-home/cx-platform-store/issues/200).
struct PackBlobsGet {
	get   Getter
	keys  [][]u8
	extra [][]u8
	nget  int
}

fn (mut s PackBlobsGet) blob(i int) ![]u8 {
	if i < s.nget {
		return s.get.get(s.keys[i]) or {
			return error('cxstore: compaction: live object ${s.keys[i].hex()} does not read')
		}
	}
	return s.extra[i - s.nget]
}

// write_compacted_from is write_compacted with the live objects named by key and read
// through `get` as the new pack is written, plus `extra` objects held whole (alias names,
// erased tombstones): the compaction holds one object's bytes at a time, not the live set
// (https://github.com/cx-home/cx-platform-store/issues/200). Same bytes on disk.
pub fn (mut b PackObjectBackend) write_compacted_from(live [][]u8, extra [][]u8, get Getter) ! {
	mut keys := [][]u8{cap: live.len + extra.len}
	keys << live
	for e in extra {
		keys << object_name(e)
	}
	mut src := PackBlobsGet{
		get:   get
		keys:  keys
		extra: extra
		nget:  live.len
	}
	b.write_compacted_src(keys, mut src)!
}

fn (mut b PackObjectBackend) write_compacted_src(keys [][]u8, mut src PackBlobs) ! {
	b.leadio_settle()!
	if b.keyed {
		return error('keyed pack backend: use write_compacted_keyed')
	}
	if b.sealing.on {
		return error('cxstore: a log seal is in flight — the store joins it before a compaction')
	}
	os.mkdir_all(b.dir)!
	final := os.join_path(b.dir, pack_compacted_name)
	tmp := final + '.tmp'
	_ := write_pack_entries_src(tmp, keys, mut src, false, pack_filter_kind_xor, false, false)!
	os.mv(tmp, final) or {
		os.rm(tmp) or {}
		return error('compacted pack rename failed: ${err.msg()}')
	}
	for s in b.segs {
		os.rm(os.join_path(b.dir, b.seg_name(s.idx))) or {}
	}
	b.segs = []
	b.next_seg = 0
	b.gen++ // segment set replaced — abandon any in-flight fold plan
	// RULED: CO-1 (#974) — compaction REPLACES every pack in the store with a
	// freshly written one, so any v0.15-era zero slots are gone by construction;
	// nothing is left to stamp.
	b.legacy_slot_packs = []string{}
	b.pending = []KeyedPayload{}
	b.pending_ix = []u32{}
	// the compacted pack holds every live object, the log's included (the
	// caller read them through the getter): the log starts empty.
	b.active_reset()!
	b.reopen_packs()
}

// durable_keys returns every key currently durable in some pack or the log (the
// watermark) — the enumeration surface the #287 KEK-rotation walk reads (staged
// pending objects are the caller's to flush first). An error when a hash-mode log's keys
// cannot be read from it (cx-platform-store#212 P2): its callers fold one pack from this
// list, and a list missing the log's keys would leave its objects out.
pub fn (b &PackObjectBackend) durable_keys() ![][]u8 {
	b.ensure_packs()
	mut seen := map[string]bool{}
	mut out := [][]u8{}
	for r in b.packs {
		for h in r.rd.hashes() {
			hx := h.hex()
			if hx !in seen {
				seen[hx] = true
				out << h
			}
		}
	}
	ak := b.active.li_keys(b.active_src()) or {
		return error('cxstore: the active log\'s keys are unreadable: ${err.msg()}')
	}
	sk := b.sealing.idx.li_keys(b.sealing_src()) or {
		return error('cxstore: the sealing log\'s keys are unreadable: ${err.msg()}')
	}
	for xs in [ak, sk] {
		for key in xs {
			hx := key.hex()
			if hx !in seen {
				seen[hx] = true
				out << key.clone()
			}
		}
	}
	return out
}

// write_compacted_keyed is the keyed-mode compaction (#229): folds the given
// live (key, envelope) entries into a single v2 `store.cxpack`, drops the
// segments, and resets the durable watermark to exactly those keys. The caller
// supplies envelopes it read back via get_object_raw (or freshly re-sealed), so
// compaction never decrypts. The new pack is written to a temp file and
// installed by atomic rename (a crash mid-write leaves the previous pack whole
// — the durability posture #287 rotation relies on; the segments are dropped
// only after the rename).
pub fn (mut b PackObjectBackend) write_compacted_keyed(entries []KeyedPayload) ! {
	b.leadio_settle()!
	if b.sealing.on {
		return error('cxstore: a log seal is in flight — the store joins it before a compaction')
	}
	if !b.keyed {
		return error('non-keyed pack backend: use write_compacted')
	}
	os.mkdir_all(b.dir)!
	final := os.join_path(b.dir, pack_compacted_name)
	tmp := final + '.tmp'
	write_pack_keyed(tmp, entries)!
	os.mv(tmp, final) or {
		os.rm(tmp) or {}
		return error('compacted pack rename failed: ${err.msg()}')
	}
	for s in b.segs {
		os.rm(os.join_path(b.dir, b.seg_name(s.idx))) or {}
	}
	b.segs = []
	b.next_seg = 0
	b.gen++ // segment set replaced — abandon any in-flight fold plan
	// RULED: CO-1 (#974) — compaction REPLACES every pack in the store with a
	// freshly written one, so any v0.15-era zero slots are gone by construction;
	// nothing is left to stamp.
	b.legacy_slot_packs = []string{}
	b.pending = []KeyedPayload{}
	b.pending_ix = []u32{}
	b.active_reset()!
	b.reopen_packs()
}

// load_objects discovers every pack (compacted + all segments) and reads each
// object once, returning them as hex(hash) → payload for the caller to populate
// the in-memory graph. Holds the packs open as the durable index and records the next
// segment number so the following mutation appends only its own delta.
//
// INTEGRITY (#129-C / spec §4): an unreadable/unopenable pack or an unreadable
// object is a HARD error, never a silent skip — a dropped object is data loss
// masquerading as success.
pub fn (mut b PackObjectBackend) load_objects() !map[string][]u8 {
	paths, max_seg := b.discover_packs()
	mut out := map[string][]u8{}
	compacted := os.join_path(b.dir, pack_compacted_name)
	mut segs := []SegInfo{}
	mut legacy := []string{}
	for pp in paths {
		reader := open_pack(pp) or { return error('cxpack pack ${pp} unreadable: ${err.msg()}') }
		// RULED: CO-1 (#974) — the reader has just walked every entry's
		// multicodec slot; record a v0.15-era pack for the next write to stamp.
		if reader.legacy_hash_slots > 0 {
			legacy << pp
		}
		// #229 mode↔format check: a keyed (v2/encrypted) pack opened by a
		// non-keyed backend means the store is encrypted but no encrypt-key-id was
		// given; the reverse means a key was given for a plaintext store. Both are
		// HARD errors — never a silently-empty or mixed-mode store.
		if reader.keyed && !b.keyed {
			reader.close()
			return error('cxpack pack ${pp} is keyed (encrypted at rest) — reopen the store with its encrypt-key-id')
		}
		if !reader.keyed && b.keyed {
			reader.close()
			return error('cxpack pack ${pp} is not keyed (plaintext at rest) — encrypt-key-id was given for an unencrypted store; encryption cannot be enabled on existing data in place')
		}
		mut n := 0
		for h in reader.hashes() {
			payload := reader.get(h) or {
				reader.close()
				return error('cxpack ${pp}: object ${h.hex()} unreadable')
			}
			out[h.hex()] = payload
			n++
		}
		reader.close()
		if pp != compacted {
			segs << SegInfo{
				idx:  pack_seg_index(os.file_name(pp))
				size: n
			}
		}
	}
	b.reopen_packs()
	b.next_seg = max_seg + 1
	// #603: per-segment object counts feed the size-tiered fold. Discovery is
	// numeric-ordered, so `segs` is ascending by file index (gaps from #617
	// deferred folds included); duplicate objects across a crash-interrupted
	// fold pair are already deduped in `out`, and the next fold re-collapses.
	b.segs = segs
	b.legacy_slot_packs = legacy
	b.gen++ // fresh segment set — abandon any in-flight fold plan
	b.pending = []KeyedPayload{}
	b.pending_ix = []u32{}
	for p in b.sealing_replay()! {
		out[p.key.hex()] = p.blob
	}
	for p in b.active_replay(true)! {
		out[p.key.hex()] = p.blob
	}
	return out
}

// seed_index primes the backend's durability state from the pack INDEXES
// alone — the hash list of every pack, never a payload byte (#637). It is
// what a demand-paged open needs: the held-open packs (so a put skips an object
// already durable), `next_seg` (so a new segment never overwrites one on
// disk), the per-segment counts the size-tiered fold reads, and the
// generation. Cost is O(objects) index entries rather than O(bytes), and
// nothing is materialized into memory.
//
// The same keyed↔plaintext mode check load_objects performs applies here: a
// mode mismatch is a HARD error at open, never a silently mixed store.
pub fn (mut b PackObjectBackend) seed_index() ! {
	// A background fold (#617) deletes segment packs AFTER writing the folded
	// pack, so a segment can legitimately vanish between discovery and open.
	// Re-discover once and rescan; a path still listed and still unreadable on
	// the second pass is genuine corruption and fails hard.
	b.seed_index_scan() or { return b.seed_index_scan() }
}

fn (mut b PackObjectBackend) seed_index_scan() ! {
	paths, max_seg := b.discover_packs()
	compacted := os.join_path(b.dir, pack_compacted_name)
	mut segs := []SegInfo{}
	mut legacy := []string{}
	mut refs := []PackRef{cap: paths.len}
	b.drop_cached_reader()
	b.close_packs()
	for pp in paths {
		// cx-platform-store#15: each pack is held open (mmapped) as the index
		// itself — its count is the footer's, no hash is copied out.
		reader := open_pack_held(pp, b.packfd) or {
			for r in refs {
				r.rd.close()
			}
			return error('cxpack pack ${pp} unreadable: ${err.msg()}')
		}
		// RULED: CO-1 (#974) — same free observation as load_objects.
		if reader.legacy_hash_slots > 0 {
			legacy << pp
		}
		if reader.keyed && !b.keyed {
			reader.close()
			for r in refs {
				r.rd.close()
			}
			return error('cxpack pack ${pp} is keyed (encrypted at rest) — reopen the store with its encrypt-key-id')
		}
		if !reader.keyed && b.keyed {
			reader.close()
			for r in refs {
				r.rd.close()
			}
			return error('cxpack pack ${pp} is not keyed (plaintext at rest) — encrypt-key-id was given for an unencrypted store; encryption cannot be enabled on existing data in place')
		}
		n := int(reader.count)
		st := os.stat(pp) or { os.Stat{} }
		refs << PackRef{
			path: pp
			dev:  st.dev
			ino:  st.inode
			size: st.size
			rd:   reader
		}
		if pp != compacted {
			segs << SegInfo{
				idx:  pack_seg_index(os.file_name(pp))
				size: n
			}
		}
	}
	b.olp_hold()
	b.packs = refs
	b.olp_unhold()
	b.next_seg = max_seg + 1
	b.segs = segs
	b.legacy_slot_packs = legacy
	b.gen++
	b.pending = []KeyedPayload{}
	b.pending_ix = []u32{}
	b.sealing_replay()!
	b.active_replay(false)!
}
