module store

import cxstore
import cx
import crypto.sha256
import os
import encoding.hex
import time

// cxpack:// backend persistence for the [$store] stdlib (additive — mem:// and
// file:// paths are untouched). The store's in-memory MemStore model is the
// session surface (all store methods operate on it unchanged); cxpack:// swaps
// the *persistence format* from the flat file index to the content-addressed
// pack engine (vcx/cxstore).
//
// SUBTREE-GRANULAR (#129): each doc is content-addressed into the engine's
// object graph (cxstore.store_document): every element becomes a Node object
// (children stripped, addressed via a seqtree spine) and every scalar a Leaf,
// so identical subtrees dedup across documents AND across versions of a doc
// (a one-field edit re-stores only the path from the change to the root; every
// untouched subtree object is shared). The manifest maps each store hash to its
// document-root object hash; alias names persist as raw leaf objects.
//
// Byte-exactness: the store hashes docs with render_canonical (code) and
// store-get-doc re-verifies cx_text_hash(text) == hash. On load each doc is
// reconstructed from the object graph (cxstore.load_document_from) and
// re-rendered with render_canonical — which reproduces the exact canonical bytes
// (proven across varied + adversarial constructs in
// store_subtree_objectmodel_test.v), so the store hash is preserved.
//
// PERSIST MODEL: incremental (#129-B). A mutation flushes only the DELTA since
// the last flush — the objects new to the graph go into a fresh segment pack
// `store-NNNN.cxpack`, and the new/changed/removed manifest entries are appended
// to an append-only manifest (`os.open_append`). So the durable disk work per
// mutation is O(delta) — only the new objects/records — instead of the O(live)
// re-serialization the old whole-pack snapshot did on every mutation (an O(N²)
// total cost for N puts). When
// segments — or manifest redundancy from updates/removals — accumulate past a
// threshold, the store is COMPACTED: every live object is reachability-marked
// (cxstore.mark_live), folded into a single `store.cxpack`, the manifest is
// rewritten as a clean snapshot, the segment packs are deleted, and objects no
// longer referenced by any live doc/code root or alias are reclaimed. Load
// discovers every pack (the compacted one + all segments) and replays the
// manifest, so the layout is transparent to readers.

const cxpack_manifest = '.cxpack-manifest'
const cxpack_pack = 'store.cxpack' // the compacted single pack
const cxpack_seg_prefix = 'store-' // store-NNNN.cxpack incremental segments
const cxpack_seg_suffix = '.cxpack'
// Compact once this many segment packs accrue (bounds the open-pack count and
// the cross-pack index rebuild on load).
const cxpack_compact_segments = 16

// cxpack_seg_name is the filename of segment N (zero-padded so a lexical sort of
// the directory listing is also the numeric order up to 9999 — compaction at 16
// keeps the live count far below that).
fn cxpack_seg_name(n int) string {
	mut s := n.str()
	for s.len < 4 {
		s = '0' + s
	}
	return '${cxpack_seg_prefix}${s}${cxpack_seg_suffix}'
}

// cxpack_seg_index parses the numeric index out of a segment filename, or -1 if
// the name is not a segment pack.
fn cxpack_seg_index(name string) int {
	if !name.starts_with(cxpack_seg_prefix) || !name.ends_with(cxpack_seg_suffix) {
		return -1
	}
	mid := name[cxpack_seg_prefix.len..name.len - cxpack_seg_suffix.len]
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

// cxpack_discover_packs lists the store's pack files under `root`: the compacted
// `store.cxpack` (if present) first, then every `store-NNNN.cxpack` segment in
// numeric order. Returns the absolute paths plus the highest segment index seen
// (-1 if none), used to seed seg_count on load.
fn cxpack_discover_packs(root string) ([]string, int) {
	mut paths := []string{}
	mut max_seg := -1
	if os.exists(os.join_path(root, cxpack_pack)) {
		paths << os.join_path(root, cxpack_pack)
	}
	entries := os.ls(root) or { []string{} }
	mut segs := []int{}
	for e in entries {
		idx := cxpack_seg_index(e)
		if idx >= 0 {
			segs << idx
		}
	}
	segs.sort()
	for idx in segs {
		paths << os.join_path(root, cxpack_seg_name(idx))
		if idx > max_seg {
			max_seg = idx
		}
	}
	return paths, max_seg
}

// store_cxpack_flush incrementally persists everything new since the last flush:
// the objects new to the live graph go into a fresh segment pack, and the
// new/changed/removed manifest entries are appended to the append-only manifest
// (removals as T/X tombstones). The mutation hooks (store_persist / store_append)
// route here for backend 'cxpack'. When segments or manifest redundancy build up,
// it folds them back via store_cxpack_compact.
//
// COST (#603): O(delta) end to end — both the DURABLE work (serialize/compress/
// hash/CRC only the objects new since the last flush; append only the new
// manifest records) AND the in-memory diff that finds it. The diff used to be an
// O(live) scan per mutation, which made every journal append O(journal) and sank
// publish latency linearly with history; store_graph_delta now walks only the
// doc_order tail past its scan cursor, the dirty-alias list, and (when a delete
// happened) the manifested maps. The manifested/obj_flushed watermarks remain
// the single source of truth for "what is durable" — they advance strictly
// after the segment + manifest land, so a crash or failed flush between the two
// just re-emits the same pending delta next time (self-healing unchanged).
// store_cxpack_flush — every cxpack flush, at the level of the commits it
// covers (W1-DUR, store.md §10.1): the group-commit leader's pinned batch
// level, else the strongest level a commit noted since the last flush, else
// the store's default.
fn store_cxpack_flush(mut ms MemStore) ! {
	lvl := if ms.level_pinned { ms.pinned_level } else { store_take_flush_level(mut ms) }
	store_set_flush_level(mut ms, lvl)
	defer {
		store_set_flush_level(mut ms, ms.durability)
	}
	// cx-platform-store#151 P12: a finished background seal of the log's run
	// records goes into this commit (journal_run_seal_bg.v)
	// cx-platform-store#226 S5 READ: the phase clocks of a cap rotation (journal_run_seal_bg.v)
	ft0 := time.sys_mono_now()
	next := g_226_ph_next
	g_226_ph_next = false
	store_jrun_bg_flush_pre(mut ms)!
	store_cxpack_flush_at(mut ms)!
	// cx-platform-store#151 P5 + P12: once it is durable the background seal is
	// installed; run records past their bound (or in a log due to seal) start
	// the next one, off this thread (journal_run_seal_bg.v)
	if store_jrun_seal_flushed(mut ms)! {
		if g_226_ph_armed {
			rt := time.sys_mono_now()
			store_cxpack_rotate_due(mut ms)!
			jrun_226_ph(2, rt)
		} else {
			store_cxpack_rotate_due(mut ms)!
		}
	}
	if g_226_ph_armed {
		g_226_ph_armed = false
		g_226_ph_next = true
		jrun_226_ph(7, ft0)
	} else if next {
		jrun_226_ph(6, ft0)
	}
}

// store_cxpack_rotate_due — a log due to seal starts its seal now (the run seal
// let it: journal_run_seal.v), as a flush's own due check would; with a
// checkpoint in flight it waits for the adoption, as there
fn store_cxpack_rotate_due(mut ms MemStore) ! {
	if ms.ckpt_job != unsafe { nil } {
		return
	}
	if !ms.obj_pack.seal_is_due() {
		return
	}
	mp := os.join_path(ms.root, cxpack_manifest)
	timed := g_226_ph_armed
	mut t := if timed { time.sys_mono_now() } else { u64(0) }
	if store_seal_bg_ok(ms) {
		store_seal_begin(mut ms, mp)!
		if timed {
			jrun_226_ph(3, t)
		}
	} else {
		store_seal_join(mut ms)!
		if timed {
			t = jrun_226_ph(4, t)
		}
		store_seal_count(ms.obj_pack.active_count())
		store_cxpack_persist_log_refs(mut ms, mp)!
		if timed {
			jrun_226_ph(5, t)
		}
	}
}

fn store_cxpack_flush_at(mut ms MemStore) ! {
	mut lm := lap_mark()
	if ms.root == '' {
		return
	}
	tr := fab_trace_on()
	// P24X READ: the leader's take by step (CX_COLD_STATS, group-commit leader only)
	gs := ms.gs_on
	// cx-private#2037 P32X: the step clocks are read only for a reader (the
	// trace or the leader's take by step)
	clk := tr || gs
	t0 := if clk { time.sys_mono_now() } else { u64(0) }
	mut tg := t0
	defer {
		if gs {
			ms.gs_in_ns += time.sys_mono_now() - t0
		}
	}
	store_cxpack_backend(mut ms)!
	// cx-private#2037 P24X: a leader's log append written after its lock is
	// published before this flush reads the staged set
	ms.obj_pack.leadio_settle()!
	if gs {
		tg = gs_step(15, tg)
	}
	// #784 S2b: a background checkpoint that finished is adopted first; #784
	// lever (2): so is a background seal
	store_ckpt_poll(mut ms)
	if gs {
		tg = gs_step(8, tg)
	}
	store_seal_poll(mut ms)!
	// cx-platform-store#17: a manifest held open under the root proves the root
	// exists — the per-flush mkdir (access + stat) runs only until it is.
	// cx-private#2037 P32X: the manifest's path joined once a root
	if ms.mp_root != ms.root || ms.mp_path == '' {
		ms.mp_path = os.join_path(ms.root, cxpack_manifest)
		ms.mp_root = ms.root
	}
	mp := ms.mp_path
	if !ms.manifest_made && !ms.manifest_log.is_open_on(mp) {
		os.mkdir_all(ms.root) or { return error('cxpack ${ms.root}: mkdir failed: ${err.msg()}') }
	}
	if gs {
		tg = gs_step(15, tg)
	}

	// 1. OBJECT layer (through the seam): stage every object new to the live graph
	//    into the pack ObjectBackend. put_object is content-addressed and idempotent
	//    — an object already durable in some pack (the backend's flushed watermark)
	//    is skipped, so only objects new since the last flush are staged. This is
	//    the live consumer of persist_objects/put_object (#76 seam, spec §7.1):
	//    cxpack persistence now routes THROUGH the object interface, not a hardcoded
	//    write_pack of a caller-diffed payload list. #229: on an encrypted store
	//    the objects route through the EncryptingWrapper instead — same seam, same
	//    plaintext keys, AEAD envelopes staged keyed on the pack backend.
	// #603: stage only the sink TAIL past the durability watermark — the
	// per-mutation flush is O(delta), not O(every object ever). The
	// watermark advances at step 5 (after the segment + manifest land), so
	// a failed flush re-stages the same tail (self-healing unchanged).
	mut staged_upto := 0
	if ms.enc_key_id != '' {
		staged_upto = cxstore.persist_objects_from(mut ms.obj_pack_enc, ms.obj_sink, ms.obj_flushed) or {
			return error('cxpack ${ms.root}: object stage failed: ${err.msg()}')
		}
	} else {
		staged_upto = cxstore.persist_objects_from(mut ms.obj_pack, ms.obj_sink, ms.obj_flushed) or {
			return error('cxpack ${ms.root}: object stage failed: ${err.msg()}')
		}
	}

	// 2. Manifest delta (the REFS layer — store-key → doc-root, and aliases):
	//    the ONE shared O(delta) computation (store_graph_delta, #603 — the
	//    former inline copy here is retired). The alias NAMES the A/X records
	//    reference are themselves content-addressed objects (raw leaves of the
	//    name bytes); stage them through the seam so replay can resolve them
	//    (put_object dedups if already present — re-staging a tombstoned name
	//    is an idempotent no-op that also self-heals a missing name object).
	t_staged := if clk { time.sys_mono_now() } else { u64(0) }
	if gs {
		gs_add(9, t_staged - tg)
		tg = t_staged
	}
	lap_at(mut lm, 8)
	// P22X step 5 (CX_2037_LEANAPP=1): on the active log the delta writes its records
	// once, into the text the log appends (d.blob), not a string a line copied again
	lean := leanapp_on() && ms.obj_pack.active_on()
	d := store_graph_delta_to(ms, lean)
	lap_at(mut lm, 22)
	store_cxpack_stage_delta_names(mut ms, d)!
	lines := if d.lean && d.nlean > 0 && !ms.obj_pack.active_on() {
		d.blob.trim_right('\n').split('\n') // (the log went away mid-flush: never seen)
	} else {
		d.lines
	}
	nlines := if d.lean { d.nlean } else { lines.len }
	lap_at(mut lm, 9)
	// cx-platform-store#25: the commit's lineage acts ride the same log append
	lin := store_lineage_take_pend(mut ms)
	lap_at(mut lm, 10)

	// cx-platform-store#151: a laned commit's staged run records are its only
	// write (no document, no refs, no lineage): they reach the log here
	if ms.obj_pack.pending_count() == 0 && nlines == 0 && lin == ''
		&& ms.obj_pack.run_pending_count() == 0 {
		// Nothing reached the disk, but the scan window is settled: the staged
		// tail deduped to already-durable objects and the delta was empty —
		// advance the #603 watermarks so the same ground is not re-walked.
		if gs {
			tg = gs_step(10, tg)
		}
		ms.obj_flushed = staged_upto
		store_graph_delta_commit(mut ms, d)
		store_cxpack_release_durable(mut ms)
		if gs {
			tg = gs_step(13, tg)
		}
		return
	}

	t_delta := if clk { time.sys_mono_now() } else { u64(0) }
	if gs {
		gs_add(10, t_delta - tg)
		tg = t_delta
	}
	pending := ms.obj_pack.pending_count()
	blob := if d.lean && lines.len == 0 { d.blob } else { store_refs_blob(lines) }
	lap_at(mut lm, 23)
	if ms.obj_pack.active_on() {
		// 3+4 (cx-platform-store#17), the WRITE-AHEAD LOG: the staged objects
		// and the manifest lines that name them land in ONE append to the
		// active log and ONE fsync — the receipt is power-loss durable, and no
		// structurally whole refs record can outlive its objects because they
		// are the same write (the log's CRC-framed prefix replays or not). The
		// manifest receives the lines when the log seals (W line), or a
		// checkpoint subsumes them. Two fsyncs per put (log, then manifest)
		// were the single writer's gap to sqlite's one.
		store_cxpack_ensure_manifest(mut ms, mp, pending > 0 || nlines > 0 || lin != ''
			|| ms.obj_pack.run_pending_count() > 0)!
		ms.obj_pack.flush_with_refs_lin(if nlines > 0 { blob } else { '' }, lin) or {
			return error('cxpack ${ms.root}: log append failed: ${err.msg()}')
		}
		if lin != '' {
			ms.lineage_pend = []
		}
		if gs {
			tg = gs_step(11, tg)
		}
		// #784 S2b: the log keeps its refs records while a checkpoint is in
		// flight (its header names them by count); it seals after the adoption.
		// A finished job is adopted now; one still running is waited out only
		// once the log holds half a fold cap of objects (one more flush may add
		// several), so the segment the seal writes stays under the cap
		// (cx-platform-store#16).
		lap_at(mut lm, 11)
		if ms.obj_pack.seal_is_due() && ms.ckpt_job != unsafe { nil } {
			store_ckpt_poll(mut ms)
			// cx-private#2037 P28X (CX_2037_SEALNOW=1): the due log rotates now,
			// beside the job; its seal's sidecar and manifest appends wait for
			// the job's adoption (store_cxpack_seal_bg.v). One seal at a time:
			// a log that fills again while one is held waits as before.
			if ms.ckpt_job != unsafe { nil } && store_sealnow_on() && store_seal_bg_ok(ms)
				&& !store_jrun_holding(ms) {
				store_seal_poll(mut ms)!
				if ms.seal_job == unsafe { nil } {
					store_seal_begin(mut ms, mp)!
				}
			}
			if ms.ckpt_job != unsafe { nil } && ms.obj_pack.seal_is_due()
				&& 2 * ms.obj_pack.active_count() >= ms.obj_pack.fold_cap_objects() {
				store_ckpt_join(mut ms)
			}
		}
		// cx-platform-store#151 P5: a log holding run records the store has not
		// sealed rotates after their seal (store_cxpack_flush), not before it
		if ms.obj_pack.seal_is_due() && ms.ckpt_job == unsafe { nil } && !store_jrun_holding(ms) {
			// #784 lever (2): the group-commit leader only rotates the log;
			// a worker writes the segment and the manifest's records
			if store_seal_bg_ok(ms) {
				store_seal_begin(mut ms, mp)!
			} else {
				store_seal_join(mut ms)!
				store_seal_count(ms.obj_pack.active_count())
				store_cxpack_persist_log_refs(mut ms, mp)!
			}
		}
	} else {
		// 3. Flush the staged objects as a fresh segment pack — durable BEFORE the
		//    manifest references them, so a crash between the two leaves unreferenced
		//    objects (reclaimed at compaction), never a dangling manifest pointer.
		lap_at(mut lm, 12)
		store_cxpack_install_segment(mut ms)!
		store_cxpack_manifest_append(mut ms, mp, lines, blob)!
		if gs {
			tg = gs_step(11, tg)
		}
	}
	t_seg := if clk { time.sys_mono_now() } else { u64(0) }
	if gs {
		gs_add(12, t_seg - tg)
		tg = t_seg
	}

	t_manifest := if clk { time.sys_mono_now() } else { u64(0) }
	// 5. Advance the watermarks now that the deltas are durable.
	ms.obj_flushed = staged_upto
	lap_at(mut lm, 13)
	store_graph_delta_commit(mut ms, d)
	store_cxpack_release_durable(mut ms)
	if gs {
		tg = gs_step(13, tg)
	}

	// 6. Amortization work — never on this receipt's critical path. #617: the
	//    #603 size-tiered segment fold runs OFF the flush turn (background
	//    worker on locked stores; inline only for lockless direct-model
	//    stores — see store_cxpack_fold.v). Kicked BEFORE the compaction
	//    check so a fold backlog reads as fold_pending (should_compact stays
	//    false) instead of tripping the O(live) full compaction.
	lap_at(mut lm, 14)
	store_cxpack_fold_kick(mut ms)!
	ms.refs_delta += nlines
	//    Compaction proper: fold segments back into one pack when a genuine
	//    16-tier tower accrues, or when the append-only manifest carries
	//    materially more records than live state (updates/removals leave
	//    superseded lines that only a rewrite clears).
	live := store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	mut compacted := false
	// store.md §10.1 (cx-platform-store#18): on a group-commit leader the
	// refs records an open would replay are a checkpoint's to clear, off the
	// commit path; a compaction there (the whole pack rewritten, 31-68 ms of a
	// voter's apply at ~1,200 live refs) runs only for the segment backstop
	redundant := ms.log_records > 2 * live + 64
	refs_due := store_cxpack_refs_due(ms)
	// cx-private#2037 P32X: read only when a checkpoint or a compaction is in
	// question (its environment read was 0.4 % of a 1-writer append's thread)
	// cx-platform-store#222 F1 re-cut: the compaction choice reads the leader's predicate (F1
	// moves only where a due checkpoint runs: store_ckpt_bg_ok below)
	bg := (redundant || refs_due) && store_ckpt_bg_leader_ok(ms)
	due := refs_due || (redundant && bg)
	if ms.close_sealing {
		// cx-platform-store#154 (clause B): the close seal's commit does its own
		// write only. A compaction or a refs checkpoint here holds O(the store)
		// at the close (768,000 records: +62 MB peak); the store is closing and
		// the next open's flushes take them up as before
	} else if ms.obj_pack.should_compact() || (redundant && !bg) {
		store_cxpack_compact(mut ms)!
		compacted = true
	} else if due && ms.ckpt_job == unsafe { nil } && ms.ckpt_defer && bg {
		// #784 W1 (W=64): on the group-commit leader the checkpoint is only
		// noted here; the seal it may wait for and its freeze run in
		// store_gc_wait once the batch's log fsync is under way, the wait for
		// the seal with the op-lock released (store_gc_ckpt_freeze)
		ms.ckpt_due = true
	} else if due && ms.ckpt_job == unsafe { nil }
		&& store_seal_clear_for_checkpoint(mut ms)! {
		// cx-private#1837: the refs alone outgrew their checkpoint — write
		// the hot tier as a level (cx-platform-store#15; no object-graph
		// walk); every object they name is durable as of step 3. #784 S2b:
		// on the group-commit leader only the freeze runs here, under the
		// lock; the images are written off it (store_cxpack_ckpt_bg.v).
		if store_ckpt_bg_ok(ms) {
			if ms.ckpt_defer {
				// the group-commit leader freezes it once its log fsync is under
				// way (store_gc_wait)
				ms.ckpt_due = true
			} else {
				g_222_ckpt_jobs++
				store_ckpt_begin(mut ms)!
			}
		} else {
			// READ (cx-platform-store#222): a synchronous checkpoint on the flushing thread
			g_222_ckpt_inline++
			store_cxpack_checkpoint_mode(mut ms, false)!
		}
	}
	if gs {
		tg = gs_step(14, tg)
	}
	if tr {
		t_done := time.sys_mono_now()
		eprintln('[fab-trace side=store step=cxpack-flush objs=${pending} lines=${lines.len} live=${live} stage-us=${(t_staged - t0) / 1000} delta-us=${(t_delta - t_staged) / 1000} seg-us=${(t_seg - t_delta) / 1000} manifest-us=${(t_manifest - t_seg) / 1000} compact=${compacted} compact-us=${(t_done - t_manifest) / 1000} total-us=${(t_done - t0) / 1000}]')
	}
	lap_at(mut lm, 15)
	lap_count(16)
}

// store_cxpack_manifest_append is step 4 of a log-less flush: append the
// manifest deltas (no header — load splits on lines). #624: fsync before the
// watermarks advance — the receipt the caller returns means power-loss
// durable, not just in the page cache. A kill mid-append can still tear the
// TRAILING line; the loader treats a torn tail as WAL discard (that flush
// never returned, so nothing acked is lost).
// store_refs_blob is the text a flush appends for its refs records: each line
// ended by a newline. cx-platform-store#60: built once at its final length
// (lines.join + '\n' made the text twice on every put's flush).
fn store_refs_blob(lines []string) string {
	if lines.len == 0 {
		return '\n'
	}
	mut n := 0
	for l in lines {
		n += l.len + 1
	}
	unsafe {
		mut b := malloc_noscan(n + 1)
		mut o := 0
		for l in lines {
			vmemcpy(b + o, l.str, l.len)
			o += l.len
			b[o] = `\n`
			o++
		}
		b[n] = 0
		return b.vstring_with_len(n)
	}
}

fn store_cxpack_manifest_append(mut ms MemStore, mp string, lines []string, blob string) ! {
	if lines.len == 0 {
		return
	}
	// cx-platform-store#17: the manifest is held open and fsynced on ITS
	// descriptor — the old os.open_append left File.fd = 0, so #624's
	// `C.fsync(f.fd)` synced stdin and the receipt was a page-cache one.
	appended := ms.manifest_log.append_string(mp, blob, true) or {
		return error('cxpack ${ms.root}: manifest append failed: ${err.msg()}')
	}
	if !appended {
		store_write_file_sync(mp, blob) or {
			return error('cxpack ${ms.root}: manifest write failed: ${err.msg()}')
		}
	}
}

// store_cxpack_ensure_manifest — on a FRESH root the first flush writes an
// EMPTY, fsynced manifest before anything else lands (#1652; see
// store_cxpack_install_segment), so every crash point reopens.
fn store_cxpack_ensure_manifest(mut ms MemStore, mp string, writing bool) ! {
	if writing && !ms.manifest_made && !ms.manifest_log.is_open_on(mp) && !os.exists(mp) {
		os.mkdir_all(ms.root) or {
			return error('cxpack ${ms.root}: mkdir failed: ${err.msg()}')
		}
		// cx-platform-store#151 S1: at `barrier` the empty manifest is ordered
		// before every byte the flush writes after it, which is what a crash
		// point needs; every other level keeps its full flush
		lvl := if ms.manifest_log.level == .barrier {
			cxstore.Durability.barrier
		} else {
			cxstore.Durability.full
		}
		store_write_file_at(mp, '', lvl) or {
			return error('cxpack ${ms.root}: manifest create failed: ${err.msg()}')
		}
	}
	if writing {
		ms.manifest_made = true
	}
}

// cxpack_wal_mark — the manifest line that says the first n refs records of
// the active log with generation `gen` are in the manifest (store#17). Three
// fields, so every loader parses it; an older loader ignores the type.
fn cxpack_wal_mark(gen u64, n int) string {
	return 'W\t${gen:016x}\t${n}\n'
}

// store_cxpack_persist_log_refs runs when the active log is full and carries
// refs the manifest lacks: append them with their W line (fsynced), then seal
// the log. A kill between the two reopens with the W line naming every refs
// record of the still-unreset log, so none applies twice; a kill mid-append
// tears the manifest's tail, and the log's records (all of them, the W line
// being gone) replay over the whole lines before it — the same records again,
// which leave the same state.
fn store_cxpack_persist_log_refs(mut ms MemStore, mp string) ! {
	// cx-platform-store#25: the log's lineage acts reach the sidecar first
	store_lineage_persist_log(mut ms)
	text, gen, n := ms.obj_pack.active_refs_state()
	payload := text + cxpack_wal_mark(gen, n)
	appended := ms.manifest_log.append_string(mp, payload, true) or {
		return error('cxpack ${ms.root}: manifest append failed: ${err.msg()}')
	}
	if !appended {
		store_write_file_sync(mp, payload) or {
			return error('cxpack ${ms.root}: manifest write failed: ${err.msg()}')
		}
	}
	ms.obj_pack.seal_persisted_refs() or {
		return error('cxpack ${ms.root}: log seal failed: ${err.msg()}')
	}
}

// store_cxpack_seal_log seals the active log now (its refs to the manifest
// first, when it carries any).
fn store_cxpack_seal_log(mut ms MemStore) ! {
	store_ckpt_join(mut ms) // #784 S2b: the log's header count is the job's
	store_seal_join(mut ms)!
	// cx-platform-store#151 P5: the log's runs become run objects first
	store_jrun_seal(mut ms)!
	text, _, n := ms.obj_pack.active_refs_state()
	lin, _, _ := ms.obj_pack.active_lin_state()
	if text != '' || lin != '' {
		return store_cxpack_persist_log_refs(mut ms, os.join_path(ms.root, cxpack_manifest))
	}
	if n > 0 {
		return ms.obj_pack.seal_persisted_refs()
	}
	return ms.obj_pack.active_seal_now()
}

// store_cxpack_install_segment is step 3 of store_cxpack_flush: the staged
// objects land as one segment pack, installed by atomic rename. Its own function
// because the moment right after it is a crash point every reopen must survive
// (#1652): a kill here leaves the segment durable and the manifest append
// (step 4) unrun.
//
// On a FRESH root the manifest does not exist yet, and a segment with no
// manifest is what the #129-C guard in store_cxpack_load refuses as a partially
// present store (it cannot tell that crash from a deleted manifest). So the
// first flush writes an EMPTY, fsynced manifest before it installs the first
// segment: every crash point then reopens — nothing; a record-less manifest
// alone (fresh); that manifest plus the segment (unreferenced objects, the
// later-flush case); or both whole — and the guard keeps refusing a pack
// with no manifest.
fn store_cxpack_install_segment(mut ms MemStore) ! {
	mp := os.join_path(ms.root, cxpack_manifest)
	if ms.obj_pack.pending_count() > 0 && !ms.manifest_made && !ms.manifest_log.is_open_on(mp)
		&& !os.exists(mp) {
		os.mkdir_all(ms.root) or {
			return error('cxpack ${ms.root}: mkdir failed: ${err.msg()}')
		}
		store_write_file_sync(mp, '') or {
			return error('cxpack ${ms.root}: manifest create failed: ${err.msg()}')
		}
	}
	ms.obj_pack.flush_segment() or {
		return error('cxpack ${ms.root}: segment flush failed: ${err.msg()}')
	}
}

// store_cxpack_manifest_is_recordless answers whether the manifest at `mp`
// exists and carries no record (only blank lines, which replay skips). An
// unreadable manifest is NOT record-less: the caller's guard refuses it.
fn store_cxpack_manifest_is_recordless(mp string) bool {
	if !os.exists(mp) {
		return false
	}
	content := os.read_file(mp) or { return false }
	return content.trim_space() == ''
}

// store_cxpack_backend lazily ensures the pack ObjectBackend exists for this store
// (the open path sets it, but tests construct a MemStore directly). The backend is
// rooted at ms.root and owns the object-layer durability; this MemStore keeps the
// refs layer. #229: with enc_key_id set the backend opens in KEYED mode (v2
// packs) and an EncryptingWrapper is attached over it — fail-closed here on a
// missing/malformed KEK, so an encrypted store can never be touched keyless.
fn store_cxpack_backend(mut ms MemStore) ! {
	if ms.obj_pack == unsafe { nil } {
		ms.obj_pack = if ms.enc_key_id != '' {
			cxstore.open_pack_object_backend_keyed(ms.root)
		} else {
			cxstore.open_pack_object_backend(ms.root)
		}
		ms.obj_pack.set_read_only(ms.read_only)
		// cx-platform-store#11: a flush appends to the active log, and the log
		// seals into one segment pack per pack_active_seal_objects objects —
		// not a segment pack per mutation (objectstore_pack_active.v).
		ms.obj_pack.set_active_seal(if ms.pack_seal > 0 {
			ms.pack_seal
		} else {
			cxstore.pack_active_seal_objects
		})
		// cx-platform-store#151 P5: with the run lane on, the log takes run
		// records and the seal keeps them (journal_run_seal.v); an older binary
		// refuses the v6 log they make by its magic
		if jrun_lane_on() && ms.enc_key_id == '' {
			ms.obj_pack.set_runs_on(true)
			ms.obj_pack.set_runs_seal(true)
		}
	}
	if ms.enc_key_id != '' && ms.obj_pack_enc == unsafe { nil } {
		kms := store_kek_kms(ms.enc_key_id, ms.root)!
		ms.obj_pack_enc = cxstore.new_encrypting_wrapper(ms.obj_pack, ms.enc_key_id, kms)
	}
}

// store_write_file_sync writes content to path and fsyncs it before returning
// (#624): the caller is about to treat the file as durable (rename it over a
// live manifest, or return a durability receipt) — without the fsync a power
// loss could drop acked bytes. Process kill alone never loses completed
// writes (page cache), but the journal contract is power-loss durability.
fn store_write_file_sync(path string, content string) ! {
	store_write_file_at(path, content, .full)!
}

// store_write_file_at is store_write_file_sync at level `d`: `.nosync` writes
// the file with no device flush (a seal at durability `none`, store.md §10.1,
// cx-platform-store#47).
fn store_write_file_at(path string, content string, d cxstore.Durability) ! {
	mut f := os.create(path)!
	f.write_string(content) or {
		f.close()
		return err
	}
	f.flush()
	cxstore.durable_sync(f.fd, d)
	f.close()
}

// store_cxpack_release_durable drops the in-memory sink once every object in
// it is durable (cx-platform-store#15): the sink was the session's whole
// written graph, kept for the life of the handle, so a long-lived store — a
// journal a host appends to all day — held every object it ever wrote (about
// 30 KB of resident memory per journal entry). Reads fall through the
// composite getter to the packs (store_graph_getter: sink, page cache, pack
// backend), exactly as a lazy reopen reads them; a later put of an object
// already durable is deduped by the pack backend's watermark at the next
// flush. Only when the watermark covers the whole sink — a failed flush keeps
// the tail it must re-stage.
fn store_cxpack_release_durable(mut ms MemStore) {
	if ms.obj_flushed != ms.obj_sink.len() {
		return
	}
	if ms.obj_sink.len() == 0 {
		return
	}
	ms.obj_sink = cxstore.ObjectSink{}
	ms.obj_flushed = 0
}

// store_cxpack_stage stages one content-addressed object on the store's pack
// backend, routing through the EncryptingWrapper when the store is encrypted
// (#229) — the returned key is the PLAINTEXT hash either way, so the refs layer
// is mode-blind.
// store_cxpack_stage_delta_names stages the alias-name objects a delta's A/X
// records reference (raw leaves of the name bytes) so a replay can resolve
// them. Past a cold checkpoint the N/Y records carry the names inline and
// nothing is staged (store_graph_delta).
fn store_cxpack_stage_delta_names(mut ms MemStore, d GraphDelta) ! {
	if store_inline_names(ms) {
		return
	}
	// cx-platform-store#60: the plain pack stages each set alias's name under
	// the digest its A record was written with (no second sha256 + hex)
	named := ms.enc_key_id == '' && d.set_alias_names.len == d.set_aliases.len
	for i, a in d.set_aliases {
		if named {
			ms.obj_pack.put_digest(d.set_alias_names[i], d.set_alias_hex[i], a.bytes()) or {
				return error('cxpack ${ms.root}: alias-name object stage failed: ${err.msg()}')
			}
			continue
		}
		store_cxpack_stage(mut ms, a.bytes()) or {
			return error('cxpack ${ms.root}: alias-name object stage failed: ${err.msg()}')
		}
	}
	for a in d.removed_aliases {
		store_cxpack_stage(mut ms, a.bytes()) or {
			return error('cxpack ${ms.root}: alias-tombstone object stage failed: ${err.msg()}')
		}
	}
}

fn store_cxpack_stage(mut ms MemStore, payload []u8) ![]u8 {
	if ms.enc_key_id != '' {
		return ms.obj_pack_enc.put_object(payload)
	}
	return ms.obj_pack.put_object(payload)
}

// store_cxpack_compact folds every accumulated segment pack into a single
// content-addressed pack and rewrites the manifest as a clean snapshot of live
// state. Reachability is the authority (cxstore.mark_live from the live doc/code
// roots + alias-name objects): objects no longer referenced by anything live are
// dropped from both the persisted pack AND the in-memory sink — the promised
// "unreferenced objects are reclaimed at compaction". Resets all incremental
// watermarks. Also the full-snapshot entry point used directly by tests.
fn store_cxpack_compact(mut ms MemStore) ! {
	if ms.root == '' {
		return
	}
	ms.compactions++
	store_cxpack_backend(mut ms)!
	// #784 S2b: the compaction rewrites the refs and the manifest whole
	store_ckpt_join(mut ms)
	store_seal_join(mut ms)!
	os.mkdir_all(ms.root) or { return error('cxpack ${ms.root}: mkdir failed: ${err.msg()}') }
	// cx-platform-store#176: a sealed run object holding an erased payload is re-sealed
	// without it first, so the fold below leaves the old object out
	jrun_erase_reseal(mut ms)!

	// Live roots: every doc/code root object (alias names are leaves with no
	// outgoing edges, handled explicitly below so they survive even when a caller
	// populated aliases without routing the name through the sink, e.g. tests).
	mut roots := [][]u8{}
	for k in store_root_keys(ms) {
		if r := store_root(ms, k) {
			roots << r
		}
	}
	// Reachability over the live graph, resolved through the composite getter
	// — the sink holds only what is not yet durable (cx-platform-store#15,
	// store_cxpack_release_durable), the packs hold the rest.
	getter := store_graph_getter(ms)
	// https://github.com/cx-home/cx-platform-store/issues/200: a plain store's walk names the
	// live objects only — the pack write below reads each from the packs as it writes it (the
	// walk used to hold a copy of every live object: 60 live blobs of 65 KB, +3.8 MB peak for
	// one compaction). An encrypted store folds envelopes and keeps the payload walk.
	enc := ms.enc_key_id != ''
	live := if enc { cxstore.mark_live(getter, roots) } else { map[string][]u8{} }
	// https://github.com/cx-home/cx-platform-store/issues/207: the one buffer both the walk and
	// the pack write read into goes back to the collector's pool when the compaction ends (no
	// view of it outlives the pack write), so the next compaction takes its span again
	mut walk := &StoreGetScratch{}
	defer {
		unsafe { walk.buf.free() }
	}
	nofill := cxstore.Getter(StoreGraphGetterNoFill{
		ms:   ms
		held: walk
	})
	live_keys := if enc { [][]u8{} } else { cxstore.mark_live_keys(nofill, roots) }
	anames := store_alias_names(ms)

	// Alias name objects (explicit — a deleted alias's name is not a root, so it
	// is correctly excluded).
	mut name_hashes := map[string]bool{}
	mut name_payloads := [][]u8{}
	for a in anames {
		nb := a.bytes()
		nk := cxstore.object_name(nb).hex()
		if nk !in name_hashes {
			name_payloads << nb
			name_hashes[nk] = true
		}
	}
	// Erased tombstone objects (explicit, the alias-name treatment): the E
	// records reference them and attribution must survive compaction (§7b.1).
	for h in ms.erased_order {
		tomb := ms.erased[h] or { continue }
		tb := tomb.bytes()
		tk := cxstore.object_name(tb).hex()
		if tk !in name_hashes {
			name_payloads << tb
			name_hashes[tk] = true
		}
	}

	// #624 CRASH ORDERING: land the manifest SNAPSHOT before the pack fold.
	// The snapshot references only live docs/aliases, whose objects are all
	// durable in the CURRENT pack+segments — so a kill after the snapshot but
	// before the fold leaves a loadable store (extra unreferenced objects,
	// reclaimed next compaction). The OLD order (pack fold first) destroyed
	// objects that the still-on-disk append-log manifest referenced through
	// superseded/tombstoned lines: a kill in that window made the store
	// unloadable (E_STORE_INTEGRITY_MISMATCH on reopen — the #624 corruption).
	//
	// Rewrite the refs as a checkpoint (cx-private#1837: one binary image of
	// the live docs/aliases/erased records, names inline, and a manifest
	// header naming it — store_cxpack_refs.v). Temp-file (fsynced) + atomic
	// rename for both: a reopen sees either the old or the new refs, whole.
	store_cxpack_checkpoint(mut ms)!

	// Fold every live object into a single compacted pack through the backend; it
	// drops the now-folded segments and resets its durable watermark to exactly the
	// reachable set (the on-disk GC — objects no longer referenced are reclaimed).
	// #229: an encrypted store compacts ENVELOPES — each live key's at-rest bytes
	// are read back raw (staged or durable) and folded verbatim, so compaction
	// never decrypts or re-encrypts; a payload with no envelope yet (e.g. a direct
	// compact call before any flush) is sealed fresh through the wrapper.
	if enc {
		mut entries := []cxstore.KeyedPayload{cap: live.len + name_payloads.len}
		mut folded := map[string]bool{}
		for hk, p in live {
			key := hex.decode(hk) or {
				return error('cxpack ${ms.root}: bad live object key ${hk}: ${err.msg()}')
			}
			env := ms.obj_pack.get_object_raw(key) or {
				ms.obj_pack_enc.seal_envelope(key, p) or {
					return error('cxpack ${ms.root}: compaction seal failed for ${hk}: ${err.msg()}')
				}
			}
			entries << cxstore.KeyedPayload{
				key:  key
				blob: env
			}
			folded[hk] = true
		}
		for nb in name_payloads {
			key := cxstore.object_name(nb)
			if key.hex() in folded {
				continue
			}
			env := ms.obj_pack.get_object_raw(key) or {
				ms.obj_pack_enc.seal_envelope(key, nb) or {
					return error('cxpack ${ms.root}: compaction seal failed for alias name: ${err.msg()}')
				}
			}
			entries << cxstore.KeyedPayload{
				key:  key
				blob: env
			}
		}
		ms.obj_pack.write_compacted_keyed(entries) or {
			return error('cxpack ${ms.root}: compacted pack write failed: ${err.msg()}')
		}
	} else {
		ms.obj_pack.write_compacted_from(live_keys, name_payloads, nofill) or {
			return error('cxpack ${ms.root}: compacted pack write failed: ${err.msg()}')
		}
	}

	// Reset the watermarks to the compacted state: the full live state is durable
	// here (the pack backend's own watermark was reset by write_compacted), so
	// the in-memory sink is released — reads page in from the compacted pack
	// (cx-platform-store#15; it used to be rebuilt as the whole reachable set).
	ms.obj_sink = cxstore.ObjectSink{}
	ms.obj_cache = map[string][]u8{}
	store_graph_seed_watermarks(mut ms)
	ms.obj_flushed = 0
	ms.log_records = store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
}

// store_cxpack_load restores the LIVE object graph (#129-A): every object across
// every pack — the compacted `store.cxpack` plus all `store-NNNN.cxpack`
// segments (#129-B) — is loaded into ms.obj_sink (so the in-memory graph and its
// dedup are live after open), and obj_roots/doc_order/aliases are rebuilt by
// replaying the append-only manifest top-to-bottom (D/C set, A set last-wins,
// T/X remove). `docs` stays empty; reads reconstruct from the sink.
//
// INTEGRITY (#129-C): genuine corruption — an unreadable/unopenable pack, a
// malformed manifest line, a bad object hash, a referenced object missing from
// every pack, or a doc that reconstructs to nothing — is a HARD ERROR, never a
// silent skip. A silently-dropped doc is data loss masquerading as success. Only
// true non-data conditions are tolerated: a store that was never persisted (no
// files = fresh, empty), blank manifest lines, and unknown record types.
fn store_cxpack_load(mut ms MemStore) ! {
	store_cxpack_backend(mut ms)!
	mp := os.join_path(ms.root, cxpack_manifest)
	pack_paths, _ := ms.obj_pack.discover_packs()
	// the active log (cx-platform-store#11) holds objects as a pack does: a
	// root whose objects have not sealed yet has a log and no pack.
	// cx-platform-store#33: so does a sealing log a kill left (a store's first
	// seal: no segment yet, every refs record in the logs, the manifest empty)
	has_objects := pack_paths.len > 0 || ms.obj_pack.has_active_log()
		|| ms.obj_pack.has_sealing_log()
	if !os.exists(mp) && !has_objects {
		return
	}
	// #1652: a manifest with no records references nothing, so no pack is
	// missing — the first flush writes it empty before its first segment, and
	// a kill between the two leaves exactly this: a fresh root.
	if !has_objects && store_cxpack_manifest_is_recordless(mp) {
		return
	}
	if !os.exists(mp) || !has_objects {
		return error('cxpack store at ${ms.root} is incomplete (manifest/pack missing) — refusing to open a partially-present store')
	}
	// Load every object through the seam (the backend discovers segments +
	// compacted pack, reads each object once, and records its durable watermark +
	// segment number). Identical objects across packs collapse in the sink (dedup).
	// A bad pack/object is a HARD error inside load_objects (#129-C / spec §4) —
	// as is a keyed(v2)↔plaintext(v1) mode mismatch (an encrypted store opened
	// without its key, or a key given for a plaintext store).
	// #637 LAZY (the default): skip the whole-graph slurp — open populates only
	// the REFS layer below, and objects page in on first touch through the
	// composite getter (self-verifying, so corruption still refuses loudly at
	// that touch). Boot then costs O(refs) instead of O(live set), and RSS
	// tracks the working set rather than the whole graph. The eager
	// whole-graph reconstruction that used to run at every open is now the
	// explicit `[$store:verify]` pass (§ store.md), runnable on demand or in
	// the background. `[opts eager="true"]` restores load-time verification
	// for a caller that wants it inline.
	if ms.lazy_objects {
		store_cxpack_load_refs(mut ms, mp)!
		store_jrun_open_runs(mut ms)
		// #784 lever (2): a seal a kill cut short is finished before writes
		return store_seal_finish_open(mut ms, mp)
	}
	objs := ms.obj_pack.load_objects()!
	if ms.enc_key_id != '' {
		// #229: the loaded bytes are AEAD envelopes keyed by the plaintext hash —
		// decrypt + verify each into the live sink. A wrong KEK / tampered
		// envelope is a HARD open error (fail-closed), never a silent wrong doc.
		for hx, env in objs {
			key := hex.decode(hx) or {
				return error('cxpack ${ms.root}: bad object key ${hx}: ${err.msg()}')
			}
			payload := ms.obj_pack_enc.open_envelope(key, env) or {
				// W5 (M29): a subject envelope under an ABSENT `sek/` key
				// cannot be judged HERE — the erasure records that evidence a
				// lawful shred replay AFTER this slurp — so it defers to the
				// pass-2 reconciliation (covered → a finding; uncovered → the
				// loud open refusal). Everything else (wrong KEK, tampered
				// bytes) stays the hard fail-closed open error.
				if penv := cxstore.parse_envelope(env) {
					if penv.key_id.starts_with(cxstore.sek_id_prefix)
						&& cxstore.is_key_unavailable(err.msg()) {
						continue
					}
				}
				return error('cxpack ${ms.root}: object ${hx} failed to decrypt (wrong KEK or corrupt envelope): ${err.msg()}')
			}
			ms.obj_sink.put(payload)
		}
	} else {
		for _, payload in objs {
			ms.obj_sink.put(payload)
		}
	}
	store_cxpack_replay(mut ms, mp, true)!
	store_jrun_open_runs(mut ms)
	return store_seal_finish_open(mut ms, mp)
}

// store_cxpack_load_refs is the #637 LAZY open: replay the refs layer with no
// whole-graph slurp and no load-time doc reconstruction. Alias-name objects
// (the few the replay itself needs) page in through the composite getter.
fn store_cxpack_load_refs(mut ms MemStore, mp string) ! {
	// The eager path seeded the pack backend's durability state as a side
	// effect of slurping every object; a lazy open seeds it from the pack
	// INDEXES instead (hash lists, never payloads — O(objects) index entries,
	// no bytes materialized). Without this the next flush would restart the
	// segment numbering and overwrite a pack on disk, and put_object would
	// re-persist objects already durable.
	ms.obj_pack.seed_index()!
	return store_cxpack_replay(mut ms, mp, false)
}

// store_cxpack_replay applies the manifest's append-log to the refs layer.
// `verify_docs` runs the #129-C whole-graph pass (every live doc must
// reconstruct) — true on an eager open, false on a lazy one, where the same
// guarantee is enforced per-object at first touch (the self-verifying getter)
// and wholesale by the explicit `[$store:verify]` pass.
fn store_cxpack_replay(mut ms MemStore, mp string, verify_docs bool) ! {
	ms.grp_del = map[string]&GrpDelSet{} // cx-platform-store#185: read again from the replayed aliases
	// the COMPOSITE getter: the sink for an eager open (already whole), the
	// pack backend for a lazy one (paging + caching per hash).
	getter := store_graph_getter(ms)
	content := os.read_file(mp) or {
		return error('cxpack manifest ${mp} unreadable: ${err.msg()}')
	}

	// #624 TWO-PASS REPLAY. Pass 1 applies the append-log records to the refs
	// maps WITHOUT verifying doc reconstruction; pass 2 verifies exactly the
	// FINAL live state. Eager per-line verification was wrong twice over: it
	// hard-failed on docs a LATER tombstone removes (whose objects a compaction
	// legitimately reclaimed — the pre-#624 crash-window corruption, now also
	// the recovery path for stores damaged by the old ordering), and it did
	// wasted graph walks for superseded records.
	//
	// TORN TAIL (WAL discard): a kill mid-append can tear the manifest's LAST
	// line STRUCTURALLY — wrong field count, or a truncated/odd hex hash. The
	// flush that wrote it never returned, so nothing acked is lost; the tail
	// is discarded LOUDLY (stderr) and the store opens at the last whole
	// record. The rule is deliberately structural-only: the flush fsyncs the
	// segment BEFORE the manifest line, so a structurally whole record always
	// has durable objects — a whole record that fails pass-2 verification is
	// GENUINE corruption and stays a hard error (#129-C), as does any
	// structural defect before the final record.
	all_lines := content.split_into_lines()
	mut recs := [][]string{cap: all_lines.len}
	for line in all_lines {
		if line.len == 0 || line.trim_space() == '' {
			continue
		}
		recs << line.split('\t')
	}
	// cx-private#1837: a manifest that opens with the refs header names a
	// checkpoint holding every record up to it; only the records after the
	// header are a delta to replay (store_cxpack_refs.v).
	// cx-platform-store#15: a v3 header names the base (S) and the levels
	// above it (L), oldest first.
	mut ck_names := []string{}
	mut ck_sums := []string{}
	if recs.len > 0 && recs[0].len == 2 && (recs[0].join('\t') == cxpack_refs_header
		|| recs[0].join('\t') == cxpack_refs_header_v2) {
		if recs.len < 2 || recs[1].len != 3 || recs[1][0] != 'S' {
			return error('cxpack manifest ${mp}: refs header without its checkpoint record')
		}
		mut n := 1
		for n < recs.len && recs[n].len == 3
			&& ((recs[n][0] == 'S' && n == 1) || (recs[n][0] == 'L' && recs[0][1] == 'v3')) {
			nm := recs[n][2]
			if nm.contains('/') || !nm.starts_with(cxpack_refs_prefix) {
				return error('cxpack manifest ${mp}: bad refs checkpoint name ${nm}')
			}
			ck_sums << recs[n][1]
			ck_names << nm
			g := nm[cxpack_refs_prefix.len..].int()
			if g > ms.refs_gen {
				ms.refs_gen = g
			}
			n++
		}
		recs = recs[n..].clone()
		ms.refs_crc = ck_sums[ck_sums.len - 1]
	}
	// cx-platform-store#17: the refs records the active log (the write-ahead
	// log) carries that the manifest lacks replay after the manifest's own:
	// its last `W <gen> <n>` line naming this log says how many it already
	// holds. They are CRC-framed whole records, so the torn-tail rule below
	// stays the manifest's own last line.
	manifest_n := recs.len
	// #784 lever (2): a sealing log an open found (a seal a kill cut short)
	// replays first, then the active log — each past its own W line
	for li, lr in ms.obj_pack.logs_refs_replayed() {
		if lr.refs.len == 0 {
			continue
		}
		gen_hex := '${lr.gen:016x}'
		mut skip := 0
		for r in recs[..manifest_n] {
			if r.len == 3 && r[0] == 'W' && r[1] == gen_hex {
				skip = r[2].int()
			}
		}
		if li == 0 && ms.obj_pack.sealing_on() {
			ms.obj_pack.sealing_refs_persisted_upto(skip)
		} else {
			ms.obj_pack.refs_persisted_upto(skip)
		}
		for k in skip .. lr.refs.len {
			for line in lr.refs[k].split_into_lines() {
				if line.trim_space() != '' {
					recs << line.split('\t')
				}
			}
		}
	}
	// A refused load leaves NO partial refs state (#129-C: the caller sees a
	// hard error and an empty view, never a silently half-loaded store).
	mut load_ok := false
	defer {
		if !load_ok {
			ms.obj_roots = map[string][]u8{}
			ms.doc_order = []
			store_order_moved(mut ms)
			ms.aliases = map[string]string{}
			ms.grp_del = map[string]&GrpDelSet{}
			ms.alias_order = []
			if ms.cold != unsafe { nil } {
				mut c := ms.cold
				c.close()
				ms.cold = unsafe { nil }
			}
			ms.cold_dead = map[string]bool{}
			ms.cold_alias_dead = map[string]bool{}
			ms.erased = map[string]string{}
			ms.erased_order = []
			ms.erased_roots = map[string]string{}
		}
	}
	if ck_names.len > 0 {
		store_cxpack_refs_install_stack(mut ms, ck_sums, ck_names)!
	}
	mut torn := false // the final record was discarded as a torn tail
	for ri, parts in recs {
		is_last := ri == manifest_n - 1
		if parts.len != 3 {
			if is_last {
				torn = true
				continue
			}
			return error('cxpack manifest ${mp}: malformed line (${parts.len} fields): ${parts.join('\t')}')
		}
		match parts[0] {
			'C' {
				// A3 (RULED 2026-08-08): the legacy computation-identity-keyed
				// code record is REFUSED LOUDLY — its key was never the hash of
				// the stored bytes, so no read path may admit it. No tolerance
				// window: re-ingest the source through put-blob.
				return error('cxpack manifest ${mp}: legacy code record ${parts[1]} — the computation-identity-keyed store form is retired (F1-prime/A3); re-ingest the source through put-blob')
			}
			'D', 'B' {
				// 'B' = F1' opaque blob (raw bytes, key = hash(raw), rehash-VERIFIED
				// in pass 2 — never presence-only).
				store_hash := parts[1]
				root := hex.decode(parts[2]) or {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: bad object hash for ${store_hash}: ${err.msg()}')
				}
				if root.len != 32 {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: object hash for ${store_hash} is ${root.len} bytes, not 32')
				}
				// (cx-platform-store#15: through the refs access path — the
				// delta replays over a cold checkpoint)
				store_root_put(mut ms, store_hash, root, parts[0] == 'B', true) // 'B' = F1' opaque blob
				store_replay_clear_erased(mut ms, store_hash) // a later put supersedes a tombstone
			}
			'N', 'Y' {
				// cx-platform-store#15: an alias record with its name inline
				// (past a cold checkpoint) — no name object to read.
				nb := hex.decode(parts[1]) or {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: bad inline alias name: ${err.msg()}')
				}
				if ck_names.len == 0 {
					return error('cxpack manifest ${mp}: an inline alias record outside a checkpointed manifest')
				}
				if parts[0] == 'N' {
					store_alias_put(mut ms, nb.bytestr(), parts[2])
				} else {
					store_alias_remove(mut ms, nb.bytestr())
				}
			}
			'A', 'X' {
				obj := hex.decode(parts[1]) or {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: bad alias object hash: ${err.msg()}')
				}
				if obj.len != 32 {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: alias name hash is ${obj.len} bytes, not 32')
				}
				payload := getter.get(obj) or {
					return error('cxpack ${ms.root}: alias ${if parts[0] == 'X' {
						'tombstone '
					} else {
						''
					}}object missing from pack: ${parts[1]}')
				}
				alias := payload.bytestr()
				if parts[0] == 'A' {
					store_alias_put(mut ms, alias, parts[2])
				} else {
					store_alias_remove(mut ms, alias)
				}
			}
			'T' {
				// #129-B: doc tombstone — remove a previously-set doc/code entry.
				store_root_delete(mut ms, parts[1])
			}
			'E' {
				// W5 erased-tombstone record (xsp store profile §7b.1): records
				// the attributed erasure; the doc's removal rode its own T line
				// in the same flush. A missing tombstone object is genuine
				// corruption — erasure evidence must never silently vanish.
				obj := hex.decode(parts[2]) or {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: bad erased tombstone object hash: ${err.msg()}')
				}
				if obj.len != 32 {
					if is_last {
						torn = true
						continue
					}
					return error('cxpack manifest ${mp}: erased tombstone hash is ${obj.len} bytes, not 32')
				}
				payload := getter.get(obj) or {
					return error('cxpack ${ms.root}: erased tombstone object missing from pack: ${parts[2]}')
				}
				store_replay_apply_erased(mut ms, parts[1], payload.bytestr())
			}
			else {} // unknown record type — forward-compatible, ignore
		}
	}
	if torn {
		eprintln('cx store: ${ms.root}: manifest tail was torn by an unclean shutdown — discarded the final (unacknowledged) record and opened at the last whole state')
	}
	// Pass 2: verify the FINAL live state (#129-C hard integrity, unchanged in
	// strength — only superseded records are no longer verified, which is also
	// the recovery path for stores damaged by the pre-#624 compaction ordering:
	// their dangling doc references are all tombstoned later in the same log).
	if verify_docs {
	for h in store_root_keys(ms) {
		root := store_root(ms, h) or { continue }
		if store_root_is_blob(ms, h) {
			// F1' opaque blob: verify key == hash(raw) — never presence-only.
			payload := getter.get(root) or {
				return error('cxpack ${ms.root}: blob object missing from pack for ${h}')
			}
			rehash := cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(payload).hex())
			if rehash != h {
				return error('cxpack ${ms.root}: blob ${h} rehashes to ${rehash}')
			}
			continue
		}
		if store_whole_doc_root(h, root) {
			// Stream 20: whole-doc object (subject-bearing) — the getter
			// self-verifies the hash, so presence is the check. A failed
			// open reconciles from evidence (M29/W5): a doc covered by a
			// journaled erase record is lawfully shredded — a finding, not
			// a load fault (the store opens; the read surface answers the
			// typed CXER1145) — while an UNCOVERED failure keeps the loud
			// open refusal, fail-closed (outage, misconfiguration, or
			// unlawful destruction must never load as clean).
			getter.get(root) or {
				msg := store_shredded_read_err(mut ms, h, root)
				if msg.contains('E_STORE_SHREDDED') {
					continue
				}
				return error('cxpack ${ms.root}: ${msg}')
			}
			continue
		}
		doc := cxstore.load_document_from(getter, root) or {
			return error('cxpack ${ms.root}: doc ${h} failed to reconstruct from the object graph (corrupt or missing object): ${err.msg()}')
		}
		if doc.elements.len == 0 {
			return error('cxpack ${ms.root}: doc ${h} reconstructed to an empty document (corruption)')
		}
	}
	}

	load_ok = true
	// Seed the watermarks to match the loaded on-disk state, so the next mutation
	// appends only its own delta. The pack backend's own watermark and the segment
	// number were seeded by load_objects; the sink was loaded FROM the packs, so
	// all of it is durable.
	store_graph_seed_watermarks(mut ms)
	ms.obj_flushed = ms.obj_sink.len()
	ms.log_records = store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	mut nrec := 0
	for r in recs {
		if !(r.len == 3 && r[0] == 'W') {
			nrec++
		}
	}
	ms.refs_delta = if torn { nrec - 1 } else { nrec }
}

