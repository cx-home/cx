module store

import code {
	caps_set_all,
}

import cx
import os
import sync

// store_lineage_test.v — durable feed lineage across daemon restarts
// (#764, RULED: FL-1; xsp_store_profile.md §5.1/§5.2).
//
// BEHAVIORAL proof of the restart-resume contract, driven through the real
// open path and the real `feed` verb entry (sx_feed_start_locked — the same
// function the XSP dispatch calls), with a "daemon restart" simulated the
// only honest way: store-close, then a fresh open of the same root from
// disk, with a fresh server over the fresh mount.
//
//   1. positions + the epoch token survive restart; a prior-boot cursor
//      RESUMES exactly (the missed acts and nothing else — no duplicates,
//      no losses), including acts appended AFTER the restart;
//   2. the narrowed CXER5020: a wrong-epoch cursor, a below-retention-floor
//      cursor (post-compaction), and an above-head cursor all refuse typed;
//   3. an upgraded / pre-lineage store (no sidecar) keeps today's behavior:
//      seed-from-snapshot under a FRESH epoch (old cursors refuse honestly);
//   4. a torn/corrupt sidecar is never trusted: fresh epoch, reseed,
//      clean rewrite.

fn lin_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn lin_open(url string) cx.Node {
	caps_set_all()
	return store_open_impl(url, '', '', false, true, map[string]string{})
}

fn lin_handle_ms(n cx.Node) &MemStore {
	mut id := 0
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'handle' {
				id = cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return store_lookup(id) or { panic('handle ${id} not registered') }
}

fn lin_put(h cx.Node, text string) string {
	r := lin_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn lin_server(handle cx.Node) &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{}
		ctx: ServeContext{
			mounts: {
				'main': handle
			}
		}
	}
}

fn lin_conn(mut srv StoreXspServer) int {
	srv.next_conn++
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:                 id
		out:                chan &SxOutFrame{cap: 1024}
		open:               true
		established:        true
		mount:              'main'
		confirmed_features: 'store-feed store-delta'
	}
	return id
}

// lin_sub drives the REAL feed verb entry with a parsed request and returns
// everything the server framed onto the connection, frames joined by a
// marker (payload text is embedded verbatim in the frame bytes).
fn lin_sub(mut srv StoreXspServer, conn_id int, stream i64, req_text string) string {
	doc := cx.parse(req_text) or { panic('req parse: ${err.msg()}') }
	req := doc.elements[0].element()
	mut c := srv.conns[conn_id] or { panic('conn ${conn_id} missing') }
	local := srv.ctx.mounts['main'] or { panic('mount missing') }
	sx_feed_start_locked(mut srv, mut c, stream, req, local)
	return lin_drain(c)
}

fn lin_drain(c &SxConn) string {
	mut outp := ''
	for {
		mut b := []u8{}
		if !sx_out_try_pop(c, mut b) {
			break
		}
		outp += b.bytestr() + '\n<<FR>>\n'
	}
	return outp
}

fn lin_count(haystack string, needle string) int {
	mut n := 0
	mut at := 0
	for {
		i := haystack.index_after(needle, at) or { break }
		n++
		at = i + needle.len
	}
	return n
}

// ── 1. restart resume: positions + epoch survive; the cursor resumes ─────

fn test_lineage_restart_resume_pack_substrate() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_resume_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	// boot 1: two docs, one alias.
	h1 := lin_open('file://${dir}')
	hash1 := lin_put(h1, '[doc n=1]')
	hash2 := lin_put(h1, '[doc n=2]')
	lin_call('store-set-alias', [h1, store_str('tag'), store_str(hash1)])
	ms1 := lin_handle_ms(h1)
	boot1 := ms1.feed_boot
	assert boot1 != '', 'epoch token minted at first open'
	assert ms1.lineage_active, 'durable lineage active on the pack substrate'
	assert store_adv_head(ms1, 'docs') == 2, 'docs head after two puts'
	assert store_adv_head(ms1, 'aliases/tag') == 1, 'alias stream head'
	sidecar := os.join_path(dir, store_lineage_name)
	assert os.exists(sidecar), 'sidecar written at first open'

	// the subscriber's cursor: it has consumed docs pos=1 (hash1) and
	// nothing on the alias stream — captured, then the daemon "restarts".
	lin_call('store-close', [h1])

	// boot 2: reopen from disk.
	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot1, 'epoch token survives restart (was per-boot before FL-1)'
	assert store_adv_head(ms2, 'docs') == 2, 'docs positions survive restart'
	assert store_adv_head(ms2, 'aliases/tag') == 1, 'alias positions survive restart'
	// positions stay monotonic across the boundary: a post-restart put
	// continues the same stream.
	hash3 := lin_put(h2, '[doc n=3]')
	assert store_adv_head(ms2, 'docs') == 3, 'post-restart put continues the docs stream'

	// resume with the PRIOR-BOOT cursor: no CXER5020; delivery continues
	// from strictly above pos=1 — hash2 (missed pre-restart) then hash3
	// (post-restart), never hash1 again (no duplicates), nothing lost.
	mut srv := lin_server(h2)
	cid := lin_conn(mut srv)
	out := lin_sub(mut srv, cid, 10, '[feed [from boot="${boot1}" [s plane="docs" pos=1]]]')
	assert !out.contains('CXER5020'), 'prior-boot cursor RESUMES: ${out}'
	assert out.contains('[feed-sub'), 'subscription established: ${out}'
	assert out.contains('boot="${boot1}"'), 'head-set anchored to the durable epoch: ${out}'
	assert out.contains('[insert plane="docs" pos=2 hash="${hash2}"'), 'missed act replays: ${out}'
	assert out.contains('[insert plane="docs" pos=3 hash="${hash3}"'), 'post-restart act delivers: ${out}'
	assert !out.contains('[insert plane="docs" pos=1'), 'consumed act is NOT redelivered: ${out}'
	assert !out.contains('[insert plane="docs" pos=1 hash="${hash1}"'), 'hash1 insert stays consumed: ${out}'
	assert lin_count(out, '[insert plane="docs"') == 2, 'exactly the two acts above the cursor: ${out}'
	i2 := out.index('[insert plane="docs" pos=2') or { panic('insert pos=2 missing') }
	i3 := out.index('[insert plane="docs" pos=3') or { panic('insert pos=3 missing') }
	assert i2 < i3, 'per-stream position order IS delivery order'
	// a stream absent from the cursor map replays from its beginning (§5.2)
	assert out.contains('[advance plane="aliases" name="tag" pos=1'), 'absent stream replays from start: ${out}'

	// wrong epoch → the typed refusal (re-seed), never silent divergence.
	cid2 := lin_conn(mut srv)
	bad := lin_sub(mut srv, cid2, 11, '[feed [from boot="not-this-epoch" [s plane="docs" pos=1]]]')
	assert bad.contains('CXER5020'), 'wrong-epoch cursor refuses typed: ${bad}'

	// above-head → typed refusal (a position this lineage never issued).
	cid3 := lin_conn(mut srv)
	ahead := lin_sub(mut srv, cid3, 12, '[feed [from boot="${boot1}" [s plane="docs" pos=99]]]')
	assert ahead.contains('CXER5020'), 'above-head cursor refuses typed: ${ahead}'

	lin_call('store-close', [h2])
}

// ── 2. bounded retention: below-floor refuses; floors survive restart ────

fn test_lineage_retention_floor_refuses_below() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_floor_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	h1 := lin_open('file://${dir}')
	hash_a := lin_put(h1, '[doc keep="no"]')
	hash_b := lin_put(h1, '[doc keep="yes"]')
	lin_call('store-delete-doc', [h1, store_str(hash_a)])
	mut ms1 := lin_handle_ms(h1)
	assert store_adv_head(ms1, 'docs') == 3, 'insert, insert, retract'
	// compact the retention (the append path fires this on the redundancy
	// heuristic; the rule is the same either way): the retracted doc's
	// history compacts away, the floor rises to its highest dropped pos.
	store_lock_enter(mut ms1)
	store_lineage_compact(mut ms1)
	store_lock_exit(mut ms1)
	assert (ms1.adv_floor['docs'] or { i64(0) }) == 3, 'floor = highest compacted-away position'
	boot1 := ms1.feed_boot

	mut srv := lin_server(h1)
	cid := lin_conn(mut srv)
	below := lin_sub(mut srv, cid, 20, '[feed [from boot="${boot1}" [s plane="docs" pos=2]]]')
	assert below.contains('CXER5020'), 'below-floor cursor refuses typed: ${below}'
	cid2 := lin_conn(mut srv)
	at := lin_sub(mut srv, cid2, 21, '[feed [from boot="${boot1}" [s plane="docs" pos=3]]]')
	assert !at.contains('CXER5020'), 'at-floor cursor (the head) resumes: ${at}'
	assert at.contains('[feed-sub'), 'subscription established: ${at}'

	// floors + the sparse retained story survive restart.
	lin_call('store-close', [h1])
	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot1, 'epoch survives the compacted restart'
	assert (ms2.adv_floor['docs'] or { i64(0) }) == 3, 'retention floor survives restart'
	assert store_adv_head(ms2, 'docs') == 3, 'head survives restart'
	mut srv2 := lin_server(h2)
	cid3 := lin_conn(mut srv2)
	full := lin_sub(mut srv2, cid3, 22, '[feed [from]]')
	// the from-empty full replay is the state-compacted story: the live doc
	// at its ORIGINAL position, the dropped history gone.
	assert full.contains('[insert plane="docs" pos=2 hash="${hash_b}"'), 'retained act at its original position: ${full}'
	assert !full.contains('hash="${hash_a}"'), 'compacted-away history is gone: ${full}'
	cid4 := lin_conn(mut srv2)
	below2 := lin_sub(mut srv2, cid4, 23, '[feed [from boot="${boot1}" [s plane="docs" pos=1]]]')
	assert below2.contains('CXER5020'), 'below-floor refusal survives restart: ${below2}'
	lin_call('store-close', [h2])
}

// ── 3. upgraded / pre-lineage store: first-boot seed, fresh epoch ─────────

fn test_lineage_first_boot_of_pre_lineage_store_seeds() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_upgrade_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	h1 := lin_open('file://${dir}')
	hash1 := lin_put(h1, '[doc pre="lineage"]')
	ms1 := lin_handle_ms(h1)
	boot1 := ms1.feed_boot
	lin_call('store-close', [h1])

	// simulate the pre-FL-1 store: state on disk, no sidecar.
	sidecar := os.join_path(dir, store_lineage_name)
	os.rm(sidecar) or { panic('sidecar missing before rm') }

	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot != '', 'fresh epoch minted'
	assert ms2.feed_boot != boot1, 'a store with no persisted lineage seeds under a FRESH epoch'
	assert store_adv_head(ms2, 'docs') == 1, 'seeded compacted-from-snapshot'
	assert os.exists(sidecar), 'the initial sidecar is written by the seed path'
	// and the old epoch's cursor refuses honestly (today's exact behavior).
	mut srv := lin_server(h2)
	cid := lin_conn(mut srv)
	old := lin_sub(mut srv, cid, 30, '[feed [from boot="${boot1}" [s plane="docs" pos=1]]]')
	assert old.contains('CXER5020'), 'pre-lineage-epoch cursor refuses typed: ${old}'
	// the from-empty replay tells the seeded story.
	cid2 := lin_conn(mut srv)
	full := lin_sub(mut srv, cid2, 31, '[feed [from]]')
	assert full.contains('hash="${hash1}"'), 'seeded story replays: ${full}'
	lin_call('store-close', [h2])
}

// ── 4. a torn sidecar is never trusted ────────────────────────────────────

fn test_lineage_torn_sidecar_reseeds_fresh_epoch() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_torn_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	h1 := lin_open('file://${dir}')
	lin_put(h1, '[doc a=1]')
	lin_put(h1, '[doc b=2]')
	ms1 := lin_handle_ms(h1)
	boot1 := ms1.feed_boot
	lin_call('store-close', [h1])

	// tear the sidecar (a crash mid-append): an unparseable tail record.
	sidecar := os.join_path(dir, store_lineage_name)
	mut f := os.open_append(sidecar) or { panic('append: ${err.msg()}') }
	f.write_string('V\tdocs\tinsert\t7\t') or { panic('tear write') }
	f.close()

	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot != boot1, 'a torn sidecar is discarded: fresh epoch, reseed'
	assert store_adv_head(ms2, 'docs') == 2, 'reseeded from the snapshot'
	// the rewritten sidecar is clean again: close + reopen resumes durably.
	boot2 := ms2.feed_boot
	lin_call('store-close', [h2])
	h3 := lin_open('file://${dir}')
	ms3 := lin_handle_ms(h3)
	assert ms3.feed_boot == boot2, 'the reseeded lineage is durable again'
	lin_call('store-close', [h3])
}

// ── 5. the document (flat-index) substrate rides the same contract ───────

fn test_lineage_document_model_survives_restart() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_doc_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	h1 := lin_open('document+file://${dir}')
	lin_put(h1, '[doc flat=1]')
	ms1 := lin_handle_ms(h1)
	assert ms1.backend == 'file', 'document model on the flat index'
	assert ms1.lineage_active, 'durable lineage active on the document substrate'
	boot1 := ms1.feed_boot
	lin_call('store-close', [h1])
	h2 := lin_open('document+file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot1, 'document-model epoch survives restart'
	assert store_adv_head(ms2, 'docs') == 1, 'document-model positions survive restart'
	lin_call('store-close', [h2])
}

// ── 6. mem:// keeps the process-lifetime story (nothing durable exists) ──

fn test_lineage_mem_backend_stays_process_lifetime() {
	h := lin_open('mem://lineage-mem')
	ms := lin_handle_ms(h)
	assert ms.feed_boot != '', 'volatile epoch minted'
	assert !ms.lineage_active, 'mem:// has no durable substrate — no sidecar'
	assert ms.lineage_path == '', 'no sidecar path for mem://'
	lin_call('store-close', [h])
}

// cx-platform-store#15: the lineage seals at the refs checkpoint — every act
// so far becomes a cold image read in place, the sidecar restarts as header
// + epoch + floors + the seal record naming the image and the checkpoint,
// and a boot from that checkpoint trusts the image and checks only the acts
// since against the refs changed since. Positions, the epoch and the act
// sequence are what they were; a seal naming another checkpoint is never
// trusted (fresh epoch, reseed).
fn test_lineage_seals_at_the_refs_checkpoint_and_boots_from_the_seal() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_seal_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h1 := lin_open('file://${dir}')
	mut ms1 := lin_handle_ms(h1)
	mut hashes := []string{}
	for i in 0 .. 5 {
		hashes << lin_put(h1, '[doc n=${i}]')
	}
	lin_call('store-set-alias', [h1, store_str('tag'), store_str(hashes[0])])
	store_lock_enter(mut ms1)
	store_cxpack_compact(mut ms1) or { panic('compact: ${err.msg()}') }
	store_lock_exit(mut ms1)
	assert ms1.lin_cold != unsafe { nil }, 'the refs checkpoint sealed the lineage'
	assert ms1.advances.len == 0, 'the sealed acts left memory'
	n1 := store_adv_len(ms1)
	assert n1 == 6, 'five inserts and an alias advance (${n1})'
	boot1 := ms1.feed_boot
	// acts after the seal append to the sidecar as before
	hashes << lin_put(h1, '[doc n=5]')
	lin_call('store-delete-doc', [h1, store_str(hashes[1])])
	sidecar := os.read_file(os.join_path(dir, store_lineage_name)) or { panic('sidecar') }
	assert sidecar.contains('\nC\t${lin_cold_prefix}'), 'the sidecar names its seal: ${sidecar}'
	lin_call('store-close', [h1])

	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot1, 'a sealed lineage reloads under the same epoch'
	assert ms2.lin_cold != unsafe { nil }, 'the boot maps the seal, it does not load it'
	assert ms2.advances.len == 2, 'only the acts since the seal are in memory (${ms2.advances.len})'
	assert store_adv_len(ms2) == 8, 'the act sequence is whole (${store_adv_len(ms2)})'
	assert store_adv_head(ms2, 'docs') == 7
	assert store_adv_head(ms2, 'aliases/tag') == 1
	a0 := store_adv_at(ms2, 0)
	assert a0.plane == 'docs' && a0.kind == 'insert' && a0.hash == hashes[0] && a0.pos == 1
	lin_put(h2, '[doc n=6]')
	assert store_adv_head(ms2, 'docs') == 8, 'a post-restart act continues the stream'
	lin_call('store-close', [h2])

	// a seal for another checkpoint is never trusted
	sp := os.join_path(dir, store_lineage_name)
	text := os.read_file(sp) or { panic('sidecar') }
	cl := text.split_into_lines().filter(it.starts_with('C\t'))[0]
	parts := cl.split('\t')
	os.write_file(sp, text.replace(cl, '${parts[0]}\t${parts[1]}\t${parts[2]}\tdeadbeef')) or {
		panic('write')
	}
	h3 := lin_open('file://${dir}')
	ms3 := lin_handle_ms(h3)
	assert ms3.feed_boot != boot1, 'a seal that names another checkpoint reseeds under a fresh epoch'
	assert ms3.lin_cold == unsafe { nil }
	lin_call('store-close', [h3])
}

// cx-platform-store#15: every refs level seals the lineage too — the acts
// since the last seal become a new SEGMENT (the sidecar's `G` records name
// the earlier ones, `C` the newest), adjacent segments merge while the older
// is no more than twice the newer, and a boot maps them all: the act
// sequence, the heads and the epoch are what they were.
fn test_lineage_seals_in_segments_at_each_refs_level() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_segs_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h1 := lin_open('file://${dir}')
	mut ms1 := lin_handle_ms(h1)
	ms1.refs_floor = 6
	mut hashes := []string{}
	mut max_segs := 0
	for i in 0 .. 160 {
		hashes << lin_put(h1, '[doc n=${i}]')
		if i % 3 == 0 {
			lin_call('store-set-alias', [h1, store_str('tag${i % 5}'), store_str(hashes[i])])
		}
		store_lock_enter(mut ms1)
		store_cxpack_flush(mut ms1) or { panic('flush: ${err.msg()}') }
		store_lock_exit(mut ms1)
		if ms1.lin_cold != unsafe { nil } && ms1.lin_cold.segs.len > max_segs {
			max_segs = ms1.lin_cold.segs.len
		}
	}
	assert ms1.lin_cold != unsafe { nil }, 'the refs levels sealed the lineage'
	assert max_segs >= 2, 'seals write segments, not the whole history (${max_segs})'
	assert max_segs <= 8, 'segments merge: O(log) of them (${max_segs})'
	n := store_adv_len(ms1)
	assert n == 160 + 54, 'every act is in the sequence (${n})'
	mut want := []string{}
	for i in 0 .. n {
		a := store_adv_at(ms1, i)
		want << '${a.plane}|${a.kind}|${a.name}|${a.hash}|${a.pos}|${a.root.hex()}'
	}
	heads := store_adv_heads(ms1)
	boot1 := ms1.feed_boot
	nsegs := ms1.lin_cold.segs.len
	mut on_disk := 0
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(lin_cold_prefix) {
			on_disk++
		}
	}
	assert on_disk == nsegs, 'merged segments are swept (${on_disk} files, ${nsegs} segments)'
	if nsegs > 1 {
		sidecar := os.read_file(os.join_path(dir, store_lineage_name)) or { panic('sidecar') }
		assert sidecar.contains('\nG\t${lin_cold_prefix}'), 'the sidecar names the earlier segments'
	}
	lin_call('store-close', [h1])

	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot1, 'a segmented lineage reloads under the same epoch'
	assert ms2.lin_cold != unsafe { nil } && ms2.lin_cold.segs.len == nsegs
	assert store_adv_len(ms2) == n
	for i in 0 .. n {
		a := store_adv_at(ms2, i)
		assert '${a.plane}|${a.kind}|${a.name}|${a.hash}|${a.pos}|${a.root.hex()}' == want[i], 'act ${i}'
	}
	assert store_adv_heads(ms2) == heads
	lin_put(h2, '[doc n=1000]')
	assert store_adv_head(ms2, 'docs') == 161, 'a post-restart act continues the stream'
	lin_call('store-close', [h2])
}

// ── cx-platform-store#27 (STORE27-1): the aliases plane is ONE stream ────

fn lin_head_set(h cx.Node) string {
	mut ms := lin_handle_ms(h)
	store_lock_enter(mut ms)
	hs := sx_head_set_locked(mut ms)
	store_lock_exit(mut ms)
	return hs
}

fn test_lineage_head_set_names_the_aliases_plane_once_and_resumes_from_it() {
	dir := os.join_path(os.temp_dir(), 'cx_lineage_plane_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h1 := lin_open('file://${dir}')
	target := lin_put(h1, '[doc n=1]')
	for i in 1 .. 51 {
		lin_call('store-set-alias', [h1, store_str('cx-journal/entry/t/${i}'), store_str(target)])
	}
	hs50 := lin_head_set(h1)
	assert lin_count(hs50, 'plane="aliases"') == 1, 'one aliases entry, not one per alias: ${hs50}'
	assert hs50.contains('[s plane="aliases" pos=50]'), 'the plane head counts every alias act: ${hs50}'
	for i in 51 .. 501 {
		lin_call('store-set-alias', [h1, store_str('cx-journal/entry/t/${i}'), store_str(target)])
	}
	hs500 := lin_head_set(h1)
	assert lin_count(hs500, '[s ') == lin_count(hs50, '[s '), 'the head set does not grow with the aliases: ${hs500}'
	assert hs500.len - hs50.len <= 2, 'only the position digits differ: ${hs50.len} -> ${hs500.len}'
	mut ms1 := lin_handle_ms(h1)
	boot := ms1.feed_boot
	// a named ref keeps its own stream in the head set, after a restart too
	root := store_root(ms1, target) or { panic('target root') }
	store_ref_advance_local(mut ms1, 'head', root.clone())
	store_cxpack_flush(mut ms1) or { panic('flush: ${err.msg()}') }
	assert lin_head_set(h1).contains('[s plane="refs" name="head" pos=1]'), 'a named ref is named: ${lin_head_set(h1)}'

	// a cursor on the plane resumes every alias act above it, in order
	mut srv := lin_server(h1)
	cid := lin_conn(mut srv)
	out := lin_sub(mut srv, cid, 20, '[feed [planes "aliases"] [from boot="${boot}" [s plane="aliases" pos=490]]]')
	assert !out.contains('CXER'), 'a plane cursor is accepted: ${out}'
	assert lin_count(out, '[advance plane="aliases"') == 10, 'exactly the ten acts above 490: ${out}'
	assert out.contains('name="cx-journal/entry/t/491" pos=1 plane-pos=491'), 'the first act above the cursor: ${out}'
	assert !out.contains('plane-pos=490 '), 'the act at the cursor is not redelivered: ${out}'
	// a per-alias cursor still resumes its alias's acts
	cid2 := lin_conn(mut srv)
	out2 := lin_sub(mut srv, cid2, 21, '[feed [planes "aliases"] [from boot="${boot}" [s plane="aliases" name="cx-journal/entry/t/7" pos=1]]]')
	assert lin_count(out2, '[advance plane="aliases"') == 499, 'a per-alias cursor skips that alias, the others replay: ${lin_count(out2, '[advance plane="aliases"')}'
	assert !out2.contains('name="cx-journal/entry/t/7" '), 'the consumed alias act is not redelivered'
	// above the plane head refuses typed
	cid3 := lin_conn(mut srv)
	ahead := lin_sub(mut srv, cid3, 22, '[feed [from boot="${boot}" [s plane="aliases" pos=501]]]')
	assert ahead.contains('CXER5020'), 'a plane cursor above its head refuses: ${ahead}'
	lin_call('store-close', [h1])

	// the plane's positions survive a restart, and the next act continues it
	h2 := lin_open('file://${dir}')
	ms2 := lin_handle_ms(h2)
	assert ms2.feed_boot == boot
	assert store_adv_head(ms2, store_alias_plane_key) == 500, 'the plane head survives restart'
	assert lin_head_set(h2).contains('[s plane="refs" name="head" pos=1]'), 'the named ref survives restart: ${lin_head_set(h2)}'
	lin_call('store-set-alias', [h2, store_str('cx-journal/entry/t/501'), store_str(target)])
	assert store_adv_head(ms2, store_alias_plane_key) == 501
	mut srv2 := lin_server(h2)
	cid4 := lin_conn(mut srv2)
	out4 := lin_sub(mut srv2, cid4, 23, '[feed [planes "aliases"] [from boot="${boot}" [s plane="aliases" pos=499]]]')
	assert lin_count(out4, '[advance plane="aliases"') == 2, 'the prior-boot plane cursor resumes across the restart: ${out4}'
	assert out4.contains('plane-pos=500') && out4.contains('plane-pos=501')
	lin_call('store-close', [h2])
}

// store.md §10 (a put-docs call is one commit; cx-platform-store#26): inside a
// flush scope the lineage acts are staged, and they reach the sidecar in ONE
// append when the scope's flush begins, before the state lands — on the
// `file` document store as on cxpack. A restart reads every one of them.
fn test_a_flush_scope_writes_its_lineage_acts_in_one_append_on_the_file_store() {
	dir := os.join_path(os.temp_dir(), 'cx_lin_stage_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h1 := lin_open('document+file://${dir}')
	mut ms := lin_handle_ms(h1)
	assert ms.backend == 'file', ms.backend
	assert ms.lineage_active && ms.lineage_path != ''
	before := os.file_size(ms.lineage_path)
	store_flush_hold(mut ms)
	for i in 0 .. 5 {
		lin_put(h1, '[f n=${i}]')
	}
	assert ms.lineage_pend.len == 5, 'the five acts are staged, not written: ${ms.lineage_pend.len}'
	assert os.file_size(ms.lineage_path) == before, 'no sidecar append inside the scope'
	store_flush_release(mut ms) or { panic(err) }
	assert ms.lineage_pend.len == 0
	assert os.file_size(ms.lineage_path) > before, 'the acts reached the sidecar at the release'
	assert store_adv_head(ms, 'docs') == 5
	lin_call('store-close', [h1])
	h2 := lin_open('document+file://${dir}')
	assert store_adv_head(lin_handle_ms(h2), 'docs') == 5, 'a restart reads every staged act'
	lin_call('store-close', [h2])
}
