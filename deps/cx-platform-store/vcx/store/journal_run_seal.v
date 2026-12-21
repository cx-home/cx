@[has_globals]
module store

// journal_run_seal.v — the run lane's SEAL (cx-platform-store#151, design-store151a
// change 3, piece P5).
//
// The active log's run records (`J`, P3) are a commit's frames as they were
// appended. The seal turns them into RUN OBJECTS: one stream's frames, contiguous,
// at most jrun_max_frames a run, encoded once by journal_run.v's codec and stored
// as one blob compressed as a block by the pack's codec (zlib). One alias names
// them all: the store's run catalog (jrun_catalog_alias), a blob listing every
// sealed run (tenant, stream, first seq, count, head hash, blob address). So refs
// and lineage grow by seals, not by records: a seal puts its run blobs, the
// catalog blob and moves the catalog alias, in ONE commit.
//
// When: at the end of a flush whose log holds at least jrun_seal_bytes() of run
// records, or is due to seal (store_cxpack.v holds the rotation back until the
// runs are sealed). The seal's commit is flushed at once (a nested flush); once
// it is durable the backend forgets the log's run records (runs_sealed) and the
// log is due to seal, so the next flush's rotation removes their bytes from disk.
//
// Crash order: until the seal's commit is durable the log's run records are the
// only home of the frames, and an open rebuilds the directory from them. After
// it, both the run objects and the records are on disk until the rotation; an
// open reads the catalog first, then the log's records, and drops the log's
// copy of frames the catalog holds when the log's frame at the catalog's last
// seq carries the catalog's head hash (the chain hash commits to every frame
// before it). A run record a sealing log holds is always sealed already
// (objectstore_pack_seal.v skips it).
//
// The directory (journal_run.v, P3) is rebuilt lazily: jrun_dir_load answers a
// store's directory from its catalog and its log at the first touch.
import code { render_canonical }
import cx
import cxstore
import os
import time

// the run blob: magic, a form byte, the run's body (zlib, or raw when zlib does
// not shrink it)
const jrun_blob_magic = 'CXJRUN1'
const jrun_form_raw = u8(0)
const jrun_form_zlib = u8(1)

// the catalog blob
const jrun_cat_magic = 'CXJRCAT1'

// the active log's form that holds run records (cxstore's pack_active_magic6)
const jrun_log_magic6 = 'CXPKLOG6'

// jrun_catalog_alias — the alias that names the store's run catalog
pub const jrun_catalog_alias = 'cx-journal/runs'

// jrun_max_frames — the most frames a run object holds (design change 3)
pub const jrun_max_frames = 4096

// the log's run bytes past which a flush seals them (CX_JRN_RUN_SEAL_BYTES; tests
// set g_jrun_seal_bytes)
const jrun_seal_bytes_default = i64(1024 * 1024)
const jrun_seal_bytes_env = os.getenv('CX_JRN_RUN_SEAL_BYTES').i64()

// cx-platform-store#212 P1: the FIRST seal of a store's runs comes due only at the log's own
// rotation size. A seal costs a short run about 0.45 MB of peak (its code pages and its
// buffers) and buys it nothing: the log is not due to rotate. From the first seal on a seal is
// due at every jrun_seal_bytes(), as before. A log of many small runs is due at the old bound:
// past jrun_seal_first_runs of them the directory's refs cost what the seal does.
// CX_STORE_212_P1=0: every seal at jrun_seal_bytes() (the form before).
const jrun_seal_first_default = i64(cxstore.pack_active_seal_bytes)
const jrun_seal_first_runs = 2048
const jrun_seal_first_off = os.getenv('CX_STORE_212_P1') == '0'

__global (
	g_jrun_seal_bytes = i64(0)
	// cx-platform-store#212 P1: the bytes the first seal comes due at (tests; 0: the default)
	g_jrun_seal_first = i64(0)
	// READ: the seals run and their time under the op-lock (the conversion and
	// its commit's flush, not the rotation)
	g_jrun_seals   = u64(0)
	g_jrun_seal_ns = u64(0)
	// READ (cx-platform-store#197 P5): the log's run record bytes those seals took
	g_jrun_seal_raw = u64(0)
	// READ (cx-platform-store#172): the sealed run blobs decoded
	// (jrun_sealed_read)
	g_jrun_sealed_reads = u64(0)
	// READ (cx-platform-store#217): the log records the reopen's chain walk read
	// (jrun_ahead_holds)
	g_jrun_ahead_reads = u64(0)
	// READ (P9): the seals' instructions (macOS; 0 elsewhere) and the bytes
	// they allocated (the collector's count on the sealing thread)
	g_jrun_seal_instr = u64(0)
	g_jrun_seal_alloc = u64(0)
	// a run blob's bytes a frame, as the last seal wrote them (P9: what a blob
	// reserves; 0 before the first seal; a stale value only sizes a buffer)
	g_jrun_z_frame = f64(0)
	// READ only in the product (https://github.com/cx-home/v/issues/125 V8): a test's
	// `fn (mut MemStore)`, called after each run blob a seal (or the adoption of a
	// background one) has put; nil: none
	g_jrun_put_seen = voidptr(0)
	// READ (https://github.com/cx-home/v/issues/125 V7): the compressor states made
	g_jrun_z_made = u64(0)
	// READ (cx-platform-store#154 P19b): the last closes that sealed the
	// log's dead runs and rotated (store_jrun_dead_due)
	g_jrun_close_seals = u64(0)
)

fn jrun_seal_bytes() i64 {
	if g_jrun_seal_bytes > 0 {
		return g_jrun_seal_bytes
	}
	if jrun_seal_bytes_env > 0 {
		return jrun_seal_bytes_env
	}
	return jrun_seal_bytes_default
}

// jrun_seal_first — the run bytes the store's first seal comes due at. A seal bound set by a
// test or the environment is the only bound, unless a test sets this one too.
fn jrun_seal_first() i64 {
	if g_jrun_seal_first > 0 {
		return g_jrun_seal_first
	}
	if jrun_seal_first_off || g_jrun_seal_bytes > 0 || jrun_seal_bytes_env > 0 {
		return jrun_seal_bytes()
	}
	return jrun_seal_first_default
}

// jrun_seal_late — the first seal waits past the seal bound (P1 is on), so a log may come due
// with many seals' worth of runs: they seal one bound at a time
fn jrun_seal_late() bool {
	return jrun_seal_first() > jrun_seal_bytes()
}

// ── the run blob ────────────────────────────────────────────────────────────

// jrun_blob_encode — a run body as its blob's bytes: the zlib stream the
// seal writes (journal_run_seal_z_notd_wasm32_emcc.c.v; its wasm twin journal_run_seal_z_d_wasm32_emcc.v); raw when it does not compress
pub fn jrun_blob_encode(body []u8) string {
	mut z := jrun_z_new()
	defer {
		z.free()
	}
	z.begin(body.len / 2 + 64)
	if blob := z.end(body) {
		if blob.len < jrun_blob_magic.len + 1 + body.len {
			return blob
		}
	}
	mut out := []u8{cap: jrun_blob_magic.len + 1 + body.len}
	out << jrun_blob_magic.bytes()
	out << jrun_form_raw
	out << body
	return out.bytestr()
}

// jrun_blob_decode — the run body a run blob holds
pub fn jrun_blob_decode(raw string) ![]u8 {
	h := jrun_blob_magic.len
	if raw.len < h + 1 || raw[..h] != jrun_blob_magic {
		return error('journal run: not a run object')
	}
	// cx-platform-store#189: the zlib stream is read where it lies (no copy of it) and
	// inflated into a buffer reserved for the body (jrun_inflate)
	return match raw[h] {
		jrun_form_raw { raw[h + 1..].bytes() }
		jrun_form_zlib { jrun_inflate(unsafe { raw.str + h + 1 }, raw.len - h - 1)! }
		else { error('journal run: run object form ${raw[h]} unknown') }
	}
}

// jrun_blob_decode_into — jrun_blob_decode into `buf`, its storage used again when it is
// large enough
fn jrun_blob_decode_into(raw string, mut buf []u8) ! {
	h := jrun_blob_magic.len
	if raw.len < h + 1 || raw[..h] != jrun_blob_magic {
		return error('journal run: not a run object')
	}
	match raw[h] {
		jrun_form_raw {
			buf.clear()
			unsafe { buf.push_many(raw.str + h + 1, raw.len - h - 1) }
		}
		jrun_form_zlib {
			jrun_inflate_into(unsafe { raw.str + h + 1 }, raw.len - h - 1, mut buf)!
		}
		else {
			return error('journal run: run object form ${raw[h]} unknown')
		}
	}
}

// ── the catalog ─────────────────────────────────────────────────────────────

// JrunSealed — one sealed run as the catalog lists it
pub struct JrunSealed {
pub:
	tenant    string
	stream    string
	first_seq int
	count     int
	head      string
	key       string // the run blob's address
}

fn jrun_cat_encode(runs []JrunSealed) string {
	mut b := []u8{cap: 16 + runs.len * 160}
	b << jrun_cat_magic.bytes()
	jrn_run_put_uv(mut b, u64(runs.len))
	for r in runs {
		jrn_run_put_str(mut b, r.tenant)
		jrn_run_put_str(mut b, r.stream)
		jrn_run_put_uv(mut b, u64(r.first_seq))
		jrn_run_put_uv(mut b, u64(r.count))
		jrn_run_put_str(mut b, r.head)
		jrn_run_put_str(mut b, r.key)
	}
	return b.bytestr()
}

fn jrun_cat_decode(raw string) ![]JrunSealed {
	if raw.len < jrun_cat_magic.len || raw[..jrun_cat_magic.len] != jrun_cat_magic {
		return error('journal run: not a run catalog')
	}
	mut rd := JrnRunReader{
		b:  raw.bytes()
		at: jrun_cat_magic.len
	}
	n := rd.int_('catalog length')!
	mut out := []JrunSealed{cap: n}
	for _ in 0 .. n {
		tenant := rd.text()!
		stream := rd.text()!
		first := rd.int_('first seq')!
		count := rd.int_('count')!
		head := rd.text()!
		key := rd.text()!
		out << JrunSealed{
			tenant:    tenant
			stream:    stream
			first_seq: first
			count:     count
			head:      head
			key:       key
		}
	}
	if rd.at != rd.b.len {
		return error('journal run: the run catalog has ${rd.b.len - rd.at} trailing bytes')
	}
	return out
}

// jrun_catalog_old — the store-wide catalog of a store in P5's form (none: no
// catalog alias; a seal in P6's form converts it to run lists and deletes it)
fn jrun_catalog_old(mut ms MemStore) ![]JrunSealed {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	key := store_alias(ms, jrun_catalog_alias) or { return []JrunSealed{} }
	raw := store_get_blob_local_view(ms, key)!
	return jrun_cat_decode(raw)!
}

// jrun_catalog — every sealed run of the store: P5's catalog, or every
// stream's run list (a READ: tests and tools; it walks the aliases)
fn jrun_catalog(mut ms MemStore) ![]JrunSealed {
	old := jrun_catalog_old(mut ms)!
	if old.len > 0 {
		return old
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	mut names := store_alias_names(ms).filter(it.starts_with(jrun_list_alias_pre))
	names.sort()
	mut out := []JrunSealed{}
	for nm in names {
		key := store_alias(ms, nm) or { continue }
		out << jrun_list_rows(ms, key)!
	}
	return out
}

// ── a stream's run list (P6 jrn-dir-window, #151 ADDENDUM 7) ────────────────
//
// The run directory (journal_run.v) holds only streams with runs not yet
// sealed: a seal lets a stream go once its commit is durable. A sealed
// stream's runs are listed by a blob of its own in the catalog's codec (that
// stream's rows), named by the stream's LIST ALIAS. A seal writes a list only
// for the streams it sealed runs of (their old rows + the new), so its commit
// is the size of what it sealed, not of the store. A read of a stream the
// directory does not hold goes list alias -> list -> run object; an append to
// it takes its seq and prev hash from its head alias (the seal's [journal-head]),
// as a classic stream does.
//
// Why an alias a stream and not an attribute of the seal's head document
// (ADDENDUM 7 2's fallback): five writers besides the seal put a stream's
// head document (the classic append, ingest, keep-newest, group compact and
// move) and each builds it from seq + hash alone, so a classic append to a
// laned stream (a payload naming a data subject) would drop the list's
// address with the head it replaces.

// the list aliases' prefix: `cx-journal/runs/<tenant>` (the default stream),
// `cx-journal/runs/<tenant>/s/<stream>` (as the head aliases)
pub const jrun_list_alias_pre = 'cx-journal/runs/'

pub fn jrun_list_alias(tenant string, stream string) string {
	if jrn_is_default(stream) {
		return '${jrun_list_alias_pre}${tenant}'
	}
	return '${jrun_list_alias_pre}${tenant}/s/${stream}'
}

// jrun_list_key — the stream's list blob address ('' none)
fn jrun_list_key(mut ms MemStore, tenant string, stream string) string {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	return store_alias(ms, jrun_list_alias(tenant, stream)) or { '' }
}

// jrun_uncached — the page cache's key of object `key` when the cache does
// not hold it now ('' else): a read the seal or the open makes once (a
// stream's old list, its old head document) is let go of the cache after it,
// as store_erase lets an erased root go — the cache kept two objects a stream
// a seal touched (P6 d2: 39,329 of them, the live set's largest share)
fn jrun_uncached(ms &MemStore, key string) string {
	if !store_objgraph_active(ms) {
		return ''
	}
	root := store_root(ms, key) or { return '' }
	hx := store_cache_key_own(root)
	return if hx in ms.obj_cache { '' } else { hx }
}

fn jrun_cache_drop(mut ms MemStore, hx string) {
	if hx != '' {
		ms.obj_cache.delete(hx)
	}
}

// jrun_sealed_read — the run a sealed run blob holds (P3's jrn_run_ref_frames
// reads a sealed ref through it)
pub fn jrun_sealed_read(msh &MemStore, key string) !JrnRun {
	return jrun_sealed_read_n(msh, key, 0)
}

// jrun_sealed_read_n — jrun_sealed_read with the frame count its row names (0: unknown)
pub fn jrun_sealed_read_n(msh &MemStore, key string, count int) !JrnRun {
	g_jrun_sealed_reads++
	raw := store_get_blob_local_view(msh, key)!
	// the body is this run's alone: its frames keep their payloads in it
	return jrn_run_decode_owned(jrun_blob_decode(raw)!, count)!
}

// ── the store's ids (the directory is kept by store id) ─────────────────────

fn jrun_store_ids(ms &MemStore) []int {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	reg := store_reg()
	mut ids := []int{}
	for id, m in reg.stores {
		if voidptr(m) == voidptr(ms) {
			ids << id
		}
	}
	l.unlock()
	if ids.len == 0 && ms.closing_ids.len > 0 {
		return ms.closing_ids.clone() // the last handle's close (P19b)
	}
	ids.sort()
	return ids
}

// ── the seal ────────────────────────────────────────────────────────────────

// store_jrun_seal_due — the log's runs are to be sealed after this flush
fn store_jrun_seal_due(ms &MemStore) bool {
	if ms.obj_pack == unsafe { nil } || !ms.obj_pack.runs_ok() || ms.obj_pack.run_count() == 0 {
		return false
	}
	// a log due to seal while a checkpoint is in flight rotates after the
	// adoption: its runs seal then (not a seal a commit until it)
	return jrun_runs_due(ms) || (ms.obj_pack.seal_is_due() && ms.ckpt_job == unsafe { nil })
}

// jrun_runs_due — the log's run records are due by their own bytes: at the seal bound once the
// store has sealed runs (or the log holds many small ones), at jrun_seal_first() before
fn jrun_runs_due(ms &MemStore) bool {
	n := ms.obj_pack.run_log_bytes()
	if n < jrun_seal_bytes() {
		return false
	}
	return ms.obj_pack.seen_sealed() || n >= jrun_seal_first()
		|| ms.obj_pack.run_log_base() >= jrun_seal_first_runs
}

// jrun_backlog — the log holds more than one seal's worth of unsealed runs and less than two
// rotations of them: a log that came due late drains by background seals of one bound each.
// Past two rotations the appends outrun the worker, and the appending thread seals (P12 (4)).
fn jrun_backlog(ms &MemStore) bool {
	if !jrun_seal_late() {
		return false
	}
	n := ms.obj_pack.run_live_bytes()
	return n > jrun_seal_bytes() && n < 2 * jrun_seal_first()
}

// store_jrun_holding — the log holds run records the store has not sealed (a
// rotation waits for the seal: store_cxpack.v)
fn store_jrun_holding(ms &MemStore) bool {
	return ms.obj_pack != unsafe { nil } && ms.obj_pack.runs_ok() && ms.obj_pack.run_count() > 0
}

// store_jrun_dead_due — cx-platform-store#154 P19b: at the store's last close,
// the active log holds at least one seal's worth (jrun_seal_bytes) of records
// a background seal already sealed, and more of them than run records not yet
// sealed. The close then seals the rest and rotates (store_cxpack_seal_log), so
// a closed store keeps no sealed record twice; the appending thread never seals
// for it (P12's row bar), and the cost is one seal of fewer bytes than the log
// drops. P19c: the bound is the records the seal reads (run_live_bytes), not
// the log's live bytes with its objects: a process that exited after one
// background seal leaves ~1 MiB dead beside ~0.75 MB of unsealed records and
// ~0.3 MB of objects, and its reopened store's close kept both copies.
fn store_jrun_dead_due(ms &MemStore) bool {
	if ms.obj_pack == unsafe { nil } || ms.read_only || ms.root == '' || !ms.obj_pack.runs_ok() {
		return false
	}
	dead, _ := ms.obj_pack.runs_dead_live()
	return dead >= jrun_seal_bytes() && dead >= ms.obj_pack.run_live_bytes()
}

// store_jrun_dir_at_close — cx-platform-store#154 P19c: at the store's last
// close, a log holding run records whose directory no append of this open
// loaded is loaded now (jrun_dir_load_of: the registry no longer resolves the
// id). The load marks the records the run objects already hold as dead
// (run_dead_mark), so store_jrun_dead_due sees a reopened store's log as it
// sees the log of the process that sealed them; and the close seal reads the
// directory, not an empty one. Nothing is added to the open.
fn store_jrun_dir_at_close(mut ms MemStore) {
	if ms.obj_pack == unsafe { nil } || ms.read_only || ms.root == '' || !ms.obj_pack.runs_ok()
		|| ms.obj_pack.run_count() == 0 {
		return
	}
	ids := jrun_store_ids(ms)
	if ids.len == 0 {
		return
	}
	mut r := jrn_run_reg_get()
	r.mu.lock()
	has := ids[0] in r.dirs
	r.mu.unlock()
	if has {
		return
	}
	d := jrun_dir_load_of(mut ms, ids[0]) or { return }
	r.mu.lock()
	if ids[0] !in r.dirs {
		r.dirs[ids[0]] = d
	}
	r.mu.unlock()
}

// store_jrun_seal — seal every run record of the active log into run objects
// (caller holds the op-lock, between flushes). Stages the seal's commit (the
// blobs, the catalog, its alias) and flushes it; then the backend forgets the
// log's run records and the log is due to seal. Answers whether it sealed.
fn store_jrun_seal(mut ms MemStore) !bool {
	// P12: a background seal in flight is adopted first (its records are the
	// log's first ones; this seal takes the rest)
	jrun_seal_bg_join(mut ms)!
	if !store_jrun_holding(ms) {
		return false
	}
	// a deferred append's runs (cx-private#2037 P24X) are the log's: the seal
	// reads each run at its place in the log, so the append is published first
	ms.obj_pack.leadio_settle()!
	ids := jrun_store_ids(ms)
	if ids.len == 0 {
		return false // not registered (a test's bare MemStore): the records stay
	}
	t0 := time.sys_mono_now()
	i0 := jrun_instructions()
	a0 := gc_thread_allocated()
	defer {
		g_jrun_seals++
		g_jrun_seal_ns += time.sys_mono_now() - t0
		g_jrun_seal_instr += jrun_instructions() - i0
		g_jrun_seal_alloc += gc_thread_allocated() - a0
	}
	mut be := ms.obj_pack
	if be.run_pending_count() > 0 {
		return false // a commit's runs are staged: the seal waits for a quiet log
	}
	g_jrun_seal_raw += u64(be.run_live_bytes())
	nlog := be.run_count()
	// the log's run records, read one at a time into one buffer (P9)
	mut rr := be.run_records()
	defer {
		rr.close()
	}
	// the directory of the first id (loaded from the catalog and the log when
	// no journal touched it); every other id's directory reloads after
	mut dir := jrn_run_dir(ids[0], true)
	// a store in P5's form (its catalog alias): this seal writes every
	// stream's list (the directory loaded the catalog whole) and deletes it
	conv_key := store_alias(ms, jrun_catalog_alias) or { '' }
	dir.mu.lock()
	mut lists := []JrunListOut{}
	mut done := []string{}
	mut heads := []JrunSealed{} // each stream's last sealed frame (first_seq = its seq)
	mut failed := ''
	mut keys := dir.streams.keys()
	keys.sort()
	mut acc := jrun_splice_new()
	defer {
		acc.free()
	}
	if dir.erased.len > 0 {
		// cx-platform-store#180: the directory's own erased set, not a copy (a copy at every
		// seal grew with the deletes ever made): dir.mu is held until every record is spliced
		// (the unlock below follows the splice loop) and the splice never writes it
		unsafe {
			acc.erased = dir.erased
			acc.erased_at = dir.erased_at
			acc.ekeys = dir.erased_keys
		}
		acc.ekeys_ok = dir.erased_kn == dir.erased.len
	}
	mut fin := []JrunSpliceOut{}
	mut side := []JrunSideRaw{} // cx-platform-store#176: the seal's sidecar (keys in acc.side)
	// the sidecar's keys, reserved from the frames this seal seals (a run's table and bits
	// are at most 29/16 bytes a frame, jrun_miss_side_enc_run; doubling left as much again)
	mut nside := i64(0)
	for k in keys {
		st := dir.streams[k] or { continue }
		for r in st.runs {
			if r.sealed == '' {
				nside += r.count
			}
		}
	}
	acc.side = []u8{cap: int(nside * 29 / 16 + (nside / jrun_max_frames + keys.len) * 16)}
	for k in keys {
		mut st := dir.streams[k] or { continue }
		mut out := []&JrnRunRef{cap: st.runs.len}
		mut first_new := -1 // the first seq this seal seals (-1: none)
		// a blob reserves what the last seal's blobs took a frame (+ 6 %), so
		// it is rarely regrown; before any seal, 3/10 of this stream's record
		// bytes a frame
		mut raw := i64(0)
		mut nf := i64(0)
		for r in st.runs {
			if r.sealed == '' {
				raw += be.run_len(r.log)
				nf += r.count
			}
		}
		if nf > 0 {
			acc.per_frame = if g_jrun_z_frame > 0 {
				g_jrun_z_frame * 1.06
			} else {
				f64(raw) / f64(nf) * 0.3
			}
			acc.left = int(nf)
		}
		for r in st.runs {
			if r.sealed == '' && (r.log < 0 || r.log >= nlog) {
				// a run that is not in the log (staged, or dropped): the seal
				// does not take a store in that state
				failed = 'run ${r.first_seq} of a stream is not in the log'
				break
			}
			if r.sealed != '' {
				if acc.on {
					f := acc.finish() or {
						failed = err.msg()
						break
					}
					out << jrun_put_spliced(mut ms, f, mut side) or {
						failed = err.msg()
						break
					}
				}
				out << r
				continue
			}
			if first_new < 0 {
				first_new = r.first_seq
			}
			body := if r.run != unsafe { nil } {
				jrn_run_encode(r.run) or {
					failed = err.msg()
					break
				}
			} else {
				rr.read(r.log) or {
					failed = err.msg()
					break
				}
			}
			// the record's frames, spliced into run objects as they are: no
			// frame is decoded and none re-encoded (P9)
			jrun_splice_record(mut acc, mut fin, body, r.count) or {
				failed = err.msg()
				break
			}
			for f in fin {
				out << jrun_put_spliced(mut ms, f, mut side) or {
					failed = err.msg()
					break
				}
			}
			fin.clear()
			if failed != '' {
				break
			}
		}
		if failed == '' && acc.on {
			if f := acc.finish() {
				out << jrun_put_spliced(mut ms, f, mut side) or {
					failed = err.msg()
					&JrnRunRef{}
				}
			} else {
				failed = err.msg()
			}
		}
		if failed != '' {
			break
		}
		st.runs = out
		st.enc = JrnRunEnc{}
		done << k
		if first_new < 0 && conv_key == '' {
			continue // nothing sealed of it now: its list and head stand
		}
		ts := k.split_nth('\x00', 2)
		if out.len > 0 {
			last := out.last()
			heads << JrunSealed{
				tenant:    ts[0]
				stream:    ts[1]
				first_seq: last.first_seq + last.count - 1
				head:      last.head
				key:       if st.alias_known { jrun_head_seen + st.alias_at } else { '' }
			}
		}
		lists << JrunListOut{
			tenant: ts[0]
			stream: ts[1]
			rows:   jrun_list_rows_of(ts[0], ts[1], out)
			whole:  st.listed || conv_key != ''
		}
	}
	dir.mu.unlock()
	if failed != '' {
		// nothing is lost: the log keeps its records; the directory reloads
		for id in ids {
			jrn_run_dir_drop(id)
		}
		return error('journal run seal: ${failed}')
	}
	for id in ids[1..] {
		jrn_run_dir_drop(id)
	}
	if acc.blob_frames > 0 {
		g_jrun_z_frame = f64(acc.blob_bytes) / f64(acc.blob_frames)
	}
	// each stream's head: one [journal-head] document + its alias a seal, in
	// the seal's commit (laned appends write none: design NOTE 10:13); a head
	// the alias already holds at or past the sealed frames is not moved back
	for h in heads {
		jrun_seal_head(mut ms, h)!
	}
	// each stream it sealed runs of: its list (old rows + the new), in the
	// seal's commit; the list it supersedes goes in the same commit
	for l in lists {
		jrun_seal_list(mut ms, l)!
	}
	jrun_miss_side_put_raw(mut ms, side, acc.side)
	if conv_key != '' {
		store_alias_delete_local(mut ms, jrun_catalog_alias)
		store_delete_local(mut ms, conv_key)
	}
	// the seal's commit, durable before the log's records are let go
	store_cxpack_flush_at(mut ms)!
	be.runs_sealed()
	be.run_seal_due()
	// the window (P6): a stream whose runs are all sealed leaves the
	// directory — its list alias and head alias answer it from here on
	jrun_dir_evict(mut dir, done)
	return true
}

// JrunListOut — a stream's list as a seal writes it: `rows` its runs as the
// directory holds them (sealed); `whole` when they are all of its sealed runs
// (the directory loaded its list), else they follow its list's rows (the
// stream came back into the directory with an append: its runs start at or
// after its list's end)
pub struct JrunListOut {
pub:
	tenant string
	stream string
	rows   []JrunSealed
	whole  bool
}

// jrun_list_rows_of — a stream's sealed refs as list rows
pub fn jrun_list_rows_of(tenant string, stream string, refs []&JrnRunRef) []JrunSealed {
	mut rows := []JrunSealed{cap: refs.len}
	for r in refs {
		if r.sealed == '' {
			continue
		}
		rows << JrunSealed{
			tenant:    tenant
			stream:    stream
			first_seq: r.first_seq
			count:     r.count
			head:      r.head
			key:       r.sealed
		}
	}
	return rows
}

// jrun_dir_evict — the window (P6): each of `keys`' streams whose runs are all
// sealed leaves the directory (its list alias and head alias answer it). The
// seal's commit is durable; op-lock held.
pub fn jrun_dir_evict(mut dir JrnRunDir, keys []string) {
	dir.mu.lock()
	mut gone := 0
	for k in keys {
		st := dir.streams[k] or { continue }
		if st.runs.all(it.sealed != '') {
			dir.streams.delete(k)
			gone++
		}
	}
	if gone > 0 {
		jrun_dir_streams_compact(mut dir)
	}
	dir.mu.unlock()
}

// jrun_dir_streams_compact — the directory's map rebuilt from the streams it
// still holds. V's map delete zeroes a key but leaves its value in the map's
// arrays (a compaction only swaps it to their end; a map of 32 or fewer never
// compacts), and the collector scans the arrays whole: every stream a seal
// evicted, with its runs and their frames, stayed reachable through the old
// arrays (https://github.com/cx-home/cx-platform-store/issues/151 P6 gate 6).
// Under the directory's lock.
fn jrun_dir_streams_compact(mut dir JrnRunDir) {
	mut fresh := map[string]&JrnRunStream{}
	for k, st in dir.streams {
		fresh[k] = st
	}
	dir.streams = fresh.move()
}

// jrun_seal_head — a stream's head alias moved to a [journal-head seq hash] of
// its last sealed frame (`h.first_seq` its seq, `h.head` its hash), unless the
// alias names a head at that seq or past it (a classic append's, or the lane's
// own while it still writes one). Staged in the seal's commit (op-lock held).
fn jrun_seal_head(mut ms MemStore, h JrunSealed) ! {
	name := jrn_head_alias_s(h.tenant, h.stream)
	if cur := store_alias(ms, name) {
		if h.key.starts_with(jrun_head_seen) && cur == h.key[jrun_head_seen.len..] {
			// (P6) the alias the stream's first laned append saw: its head is
			// before the stream's runs — moved with no document read (a seal
			// read one a stream it sealed: the page cache kept them)
			jrun_seal_head_put(mut ms, name, h)!
			return
		}
		hx := jrun_uncached(ms, cur)
		text := store_doc_text(ms, cur) or { '' }
		jrun_cache_drop(mut ms, hx)
		if e := jrn_parse_entry(text) {
			if jrn_entry_attr(e, 'seq').int() >= h.first_seq {
				return
			}
		}
	}
	jrun_seal_head_put(mut ms, name, h)!
}

// `h.key` of a head a seal writes: this prefix + the alias target the
// stream's first laned append saw ('' none: the document is read)
const jrun_head_seen = 'seen:'

fn jrun_seal_head_put(mut ms MemStore, name string, h JrunSealed) ! {
	hd := jrn_head_doc(h.first_seq, h.head)
	canonical := render_canonical(hd)
	key := cx.cx_text_hash(canonical) or { return error('journal run seal: head hash: ${err.msg()}') }
	store_tc_put(mut ms, key, canonical, hd, false, cx.Document{})!
	store_alias_set_local(mut ms, name, key)
}

// ── the streaming seal (P9 jrn-seal-stream) ─────────────────────────────────
//
// A run record (P3, in the log) and a run object hold the same codec
// (journal_run.v): a header, then frames. The seal COPIES each frame's bytes
// from the log's record into the run object it builds. Only a frame's two name
// indexes are rewritten: a record's names are its own, and a run object's are
// its own in first-use order, which is what jrn_run_encode writes for the same
// frames. So a run object's body is byte-equal to jrn_run_encode over the
// decoded, merged frames (journal_run_seal_stream_151_test.v holds them equal),
// and no string, node or tagged hash is made a frame. The body is never held
// whole: its bytes go through one chunk buffer into the compressor
// (journal_run_seal_z_notd_wasm32_emcc.c.v; its wasm twin journal_run_seal_z_d_wasm32_emcc.v), and the log's records are read one at a time into
// one buffer (cxstore RunRecords). What a seal allocates is its blobs, not its
// records. The P5 seal decoded every record (a tagged hex hash a frame:
// jrn_run_tag's string_plus_many) and re-encoded every frame (pjrn-p3d j10s:
// 149 + the encoder's share of the seal's 1,216 samples; 24.5 MB a 12,000).

// the chunk the splice hands the compressor at a time
const jrun_splice_chunk = 8 * 1024

// JrunSplice — the run object the seal is building
struct JrunSplice {
mut:
	on        bool
	z         &JrunZ = unsafe { nil }
	buf       []u8 // the chunk not yet compressed
	// the run object's names in index order, and past 8 a map of them too
	cn        []string
	names     map[string]int
	nfresh    int // the names written into the run object so far
	gen       int // bumped at each new run object: a record's name map is per run object
	algo      string
	first_seq int
	count     int
	head      [64]u8 // the last frame's raw digest
	hlen      int
	per_frame  f64 // the bytes a blob reserves a frame
	left       int // the stream's frames not yet spliced
	blob_bytes  i64 // the blobs' bytes so far
	blob_frames i64 // and their frames
	// the record being spliced: where each of its names is, and its index in
	// the run object of generation rgen (reused record to record)
	nat  []int
	nlen []int
	rmap []int
	rgen []int
	// cx-platform-store#176: the payload addresses erased in the store (the seal writes
	// their frames in the erased form); `v2` the run object holds one (version 2). With
	// any erasure the body is held whole (no spill) so its version byte can be set last
	erased map[string]bool
	// cx-platform-store#181: where each erasure stands (JrnRunDir.erased_at): a frame is
	// written in the erased form only at or before it
	erased_at map[string]int
	v2        bool
	// cx-platform-store#180: the erased addresses' filter keys (JrnRunDir.erased_keys); a
	// frame's address is computed only when its key is one of them (`ekeys_ok`: they count
	// every erased address)
	ekeys    map[u32]int
	ekeys_ok bool
	// cx-platform-store#186: the background seal's splice reads the directory's own erased set
	// (erased, erased_at, erased_keys) under its read lock, a frame at a time, not a copy of it
	// (a copy at each job grew with the deletes ever made); `live_on` the store held an erasure
	// when the job began (the body is held whole, as with `erased`)
	live    &JrnRunDir = unsafe { nil }
	live_on bool
	// the read lock is held across a batch of frames (jrun_live_batch), released at the
	// record's end (jrun_splice_record), on its error too
	live_held bool
	live_n    int
	// cx-platform-store#176: the run object's frames' payload filter keys (journal_run_miss.v),
	// one buffer for every run; `side` every finished run's keys encoded (#180)
	keys []u32
	side []u8
	// cx-platform-store#224 S2: a pool thread's splice of one planned run (journal_run_seal_bg.v,
	// jrun_pool_task): `skip` frames of the first record it reads come before the run (read for
	// their names and their chain hash, not written); `take` frames are the run's to write; with
	// `plan` on a frame that does not chain onto the run is an error (the plan was wrong)
	plan bool
	skip int
	take int
}

fn jrun_splice_new() JrunSplice {
	return JrunSplice{
		z:   jrun_z_new()
		buf:       []u8{cap: jrun_splice_chunk + 1024}
		per_frame: 64
	}
}

// name_index — the run object's index of `name` (a view: kept as a clone the
// first time), assigned in first-use order as jrn_run_encode assigns it; a
// short list is scanned, a longer one mapped
fn (mut a JrunSplice) name_index(name string) int {
	if a.cn.len <= 8 {
		for k, c in a.cn {
			if c == name {
				return k
			}
		}
		if a.cn.len < 8 {
			a.cn << name.clone()
			return a.cn.len - 1
		}
		for k, c in a.cn {
			a.names[c] = k
		}
	}
	if idx := a.names[name] {
		return idx
	}
	idx := a.cn.len
	c := name.clone()
	a.cn << c
	a.names[c] = idx
	return idx
}

// jrun_splice_raw — a splice with no compressor: each run object's blob holds
// its body raw (jrun_form_raw), whole; the splice's own cost alone
fn jrun_splice_raw() JrunSplice {
	return JrunSplice{
		buf:       []u8{cap: jrun_splice_chunk + 1024}
		per_frame: 64
	}
}

fn (mut a JrunSplice) free() {
	if a.z != unsafe { nil } {
		a.z.free()
	}
}

// jrun_live_batch — the frames the background seal screens under one read lock of the
// directory (cx-platform-store#186: a lock a frame showed in its row; a batch bounds how long
// an append waits for it)
const jrun_live_batch = 64

// erased_frame — the frame of payload filter key `fk` at `seq` of stream `skey` is written in
// the erased form: its address is erased and the erasure covers `seq`. The address is
// computed only when the key is one of the erased addresses' keys (`ekeys_ok`: they count
// every one). Live (cx-platform-store#186): the directory's own set, under its read lock,
// taken once for a batch of frames.
@[inline]
fn (mut a JrunSplice) erased_frame(fk u32, skey string, seq int, body []u8, ps0 int, pn int) ?string {
	if a.live == unsafe { nil } {
		if a.erased.len > 0 && (!a.ekeys_ok || fk in a.ekeys) {
			pad := jrun_payload_addr(jrun_view(body, ps0, pn))
			if pad in a.erased && jrun_cover(a.erased_at, pad, skey, seq) {
				return pad
			}
		}
		return none
	}
	mut dir := a.live
	if !a.live_held {
		dir.mu.rlock()
		a.live_held = true
		a.live_n = 0
	}
	mut hit := ''
	if dir.erased.len > 0 && (dir.erased_kn != dir.erased.len || fk in dir.erased_keys) {
		pad := jrun_payload_addr(jrun_view(body, ps0, pn))
		if pad in dir.erased && jrun_cover(dir.erased_at, pad, skey, seq) {
			hit = pad
		}
	}
	a.live_n++
	if a.live_n >= jrun_live_batch {
		a.live_release()
	}
	return if hit != '' { hit } else { none }
}

// live_release — the directory's read lock, if the splice holds it, let go
@[inline]
fn (mut a JrunSplice) live_release() {
	if a.live_held {
		mut dir := a.live
		dir.mu.runlock()
		a.live_held = false
	}
}

@[inline]
fn (mut a JrunSplice) spill() {
	if a.buf.len >= jrun_splice_chunk && a.z != unsafe { nil } && !(a.live_on || a.erased.len > 0) {
		a.z.feed(a.buf)
		a.buf.clear()
	}
}

// start — a new run object of `seq` on, the header jrn_run_enc_start writes:
// `hdr` the record's tenant, stream and algo fields as they are, then the
// prev-hash of kind `pk` (raw digest `praw`, or string `pstr`)
fn (mut a JrunSplice) start(hdr []u8, algo string, seq int, pk u8, praw []u8, pstr string) {
	a.on = true
	a.cn.clear()
	a.names.clear()
	a.nfresh = 0
	a.gen++
	a.count = 0
	a.hlen = 0
	a.v2 = false
	if algo != a.algo {
		a.algo = algo.clone()
	}
	a.first_seq = seq
	n := if a.left < 1 { 1 } else if a.left > jrun_max_frames { jrun_max_frames } else { a.left }
	if a.keys.cap < n {
		a.keys = []u32{cap: n}
	} else {
		a.keys.clear()
	}
	if a.z != unsafe { nil } {
		a.z.begin(int(a.per_frame * f64(n)) + 512)
	}
	a.buf.clear()
	a.buf << jrn_run_version
	unsafe { a.buf.push_many(hdr.data, hdr.len) }
	jrn_run_put_uv(mut a.buf, u64(seq))
	a.buf << pk
	match pk {
		jrn_run_prev_digest { unsafe { a.buf.push_many(praw.data, praw.len) } }
		jrn_run_prev_str { jrn_run_put_str(mut a.buf, pstr) }
		else {}
	}
}

@[inline]
fn jrun_view(b []u8, at int, n int) string {
	return if n == 0 { '' } else { unsafe { tos(&u8(b.data) + at, n) } }
}

// jrun_uvat — the varint at `at` of `b` (`n` bytes): its value and the offset
// past it; the offset is -1 when it is short or overflows (JrnRunReader.uv's
// rules, with no result to unwrap: the splice reads ~10 a frame)
@[inline]
fn jrun_uvat(b &u8, n int, at int) (u64, int) {
	mut v := u64(0)
	mut shift := u32(0)
	mut i := at
	for i < n {
		c := unsafe { b[i] }
		i++
		if shift == 63 && c > 1 {
			return 0, -1
		}
		v |= u64(c & 0x7f) << shift
		if c < 0x80 {
			return v, i
		}
		shift += 7
		if shift > 63 {
			return 0, -1
		}
	}
	return 0, -1
}

// jrun_strat — the codec string at `at`: where its bytes start, their length,
// and the offset past it (-1: short, or a length past max_i32)
@[inline]
fn jrun_strat(b &u8, n int, at int) (int, int, int) {
	l, s0 := jrun_uvat(b, n, at)
	if s0 < 0 || l > u64(max_i32) || l > u64(n - s0) {
		return 0, 0, -1
	}
	return s0, int(l), s0 + int(l)
}

// jrun_splice_record — the first `count` frames of the run record `body`
// spliced onto the run object `a` builds; a frame that does not chain on it
// (a seq gap, another prev-hash, another algo) or one past jrun_max_frames
// finishes it (onto `fin`) and starts the next. An error for any record
// jrn_run_decode refuses (journal_run_seal_stream_151_test.v (2) holds the two
// equal at every cut). `body` may be reused once it returns.
fn jrun_splice_record(mut a JrunSplice, mut fin []JrunSpliceOut, body []u8, count int) ! {
	if a.live == unsafe { nil } {
		return jrun_splice_record_in(mut a, mut fin, body, count)
	}
	// cx-platform-store#186: the directory's read lock never outlives the record
	jrun_splice_record_in(mut a, mut fin, body, count) or {
		a.live_release()
		return err
	}
	a.live_release()
}

fn jrun_splice_record_in(mut a JrunSplice, mut fin []JrunSpliceOut, body []u8, count int) ! {
	b := &u8(body.data)
	n := body.len
	if n < 1 {
		return error('journal run: short record at byte 0')
	}
	if unsafe { b[0] } != jrn_run_version {
		return error('journal run: version ${unsafe { b[0] }} is not ${jrn_run_version}')
	}
	ts0, tn, t1 := jrun_strat(b, n, 1) // tenant
	if t1 < 0 {
		return error('journal run: short tenant')
	}
	ss0, sn, s1 := jrun_strat(b, n, t1) // stream
	if s1 < 0 {
		return error('journal run: short stream')
	}
	// cx-platform-store#181: the record's stream key, for "is this frame at or before the
	// erasure of its payload" (only when the store holds an erasure)
	skey := if a.live_on || a.erased.len > 0 {
		jrn_run_key(jrun_view(body, ts0, tn), jrun_view(body, ss0, sn))
	} else {
		''
	}
	as0, an, a1 := jrun_strat(b, n, s1)
	if a1 < 0 {
		return error('journal run: short algo')
	}
	hdr := body[1..a1]
	algo := jrun_view(body, as0, an) // a view: cloned only by start
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 {
		return error('journal run: hash algo `${algo}` has no frame form')
	}
	fs, f1 := jrun_uvat(b, n, a1)
	if f1 < 0 || fs > u64(max_i32) {
		return error('journal run: first seq out of range')
	}
	first_seq := int(fs)
	if first_seq < 1 {
		return error('journal run: first seq ${first_seq} is below 1')
	}
	if f1 >= n {
		return error('journal run: short record at byte ${f1}')
	}
	pk := unsafe { b[f1] }
	mut at := f1 + 1
	// the prev digest's offset (no slice is assigned: V would copy it)
	mut pat := 0
	mut pstr := ''
	match pk {
		jrn_run_prev_genesis {}
		jrn_run_prev_digest {
			if dlen > n - at {
				return error('journal run: short prev-hash at byte ${at}')
			}
			pat = at
			at += dlen
		}
		jrn_run_prev_str {
			ps0, pn, p1 := jrun_strat(b, n, at)
			if p1 < 0 {
				return error('journal run: short prev-hash at byte ${at}')
			}
			pstr = jrun_view(body, ps0, pn)
			at = p1
		}
		else {
			return error('journal run: prev-hash kind ${pk}')
		}
	}
	a.nat.clear()
	a.nlen.clear()
	a.rmap.clear()
	a.rgen.clear()
	mut i := 0
	for at < n && i < count {
		seq := first_seq + i
		if seq == max_i32 {
			return error('journal run: seq past ${max_i32}')
		}
		if a.plan {
			if a.skip > 0 {
				at = jrun_skip_frame(mut a, b, n, at, dlen)!
				a.skip--
				i++
				continue
			}
			if a.take <= 0 {
				break
			}
		}
		chained := a.on && a.first_seq + a.count == seq && a.count < jrun_max_frames
			&& (i > 0 || (pk == jrn_run_prev_digest && a.hlen == dlen
			&& unsafe { vmemcmp(b + pat, &a.head[0], dlen) } == 0)) && a.algo == algo
		if !chained {
			if a.plan && a.on {
				return error('journal run seal pool: frame ${seq} does not chain onto the planned run')
			}
			mut prev := [64]u8{}
			plen := a.hlen
			unsafe { vmemcpy(&prev[0], &a.head[0], plen) } // a frame before in this record
			if a.on {
				fin << a.finish()!
			}
			if i == 0 {
				a.start(hdr, algo, seq, pk, if pk == jrn_run_prev_digest {
					body[pat..pat + dlen]
				} else {
					body[0..0]
				}, pstr)
			} else {
				a.start(hdr, algo, seq, jrn_run_prev_digest, unsafe { (&prev[0]).vbytes(plen) },
					'')
			}
		}
		// actor, authority
		for _ in 0 .. 2 {
			niv, n1 := jrun_uvat(b, n, at)
			if n1 < 0 || niv > u64(max_i32) {
				return error('journal run: short name index at byte ${at}')
			}
			ni := int(niv)
			at = n1
			if ni > a.nat.len {
				return error('journal run: name index ${ni} past the run names (${a.nat.len})')
			}
			if ni == a.nat.len {
				s0, sl, e1 := jrun_strat(b, n, at)
				if e1 < 0 {
					return error('journal run: short name at byte ${at}')
				}
				at = e1
				a.nat << s0
				a.nlen << sl
				a.rmap << -1
				a.rgen << -1
			}
			if a.rgen[ni] != a.gen {
				a.rmap[ni] = a.name_index(jrun_view(body, a.nat[ni], a.nlen[ni]))
				a.rgen[ni] = a.gen
			}
			idx := a.rmap[ni]
			if idx >= a.nfresh {
				// its first use in this run object: the index, then the name
				a.nfresh = idx + 1
				jrn_run_put_uv(mut a.buf, u64(idx))
				jrn_run_put_str(mut a.buf, a.cn[idx])
			} else {
				jrn_run_put_uv(mut a.buf, u64(idx))
			}
		}
		// ts, payload and digest: their bytes as they are
		f0 := at
		if at >= n {
			return error('journal run: short ts at byte ${at}')
		}
		tk := unsafe { b[at] }
		at++
		match tk {
			jrn_run_ts_secs, jrn_run_ts_ms {
				_, u1 := jrun_uvat(b, n, at)
				if u1 < 0 {
					return error('journal run: short ts at byte ${at}')
				}
				at = u1
			}
			jrn_run_ts_str {
				_, _, u1 := jrun_strat(b, n, at)
				if u1 < 0 {
					return error('journal run: short ts at byte ${at}')
				}
				at = u1
			}
			else {
				return error('journal run: ts kind ${tk}')
			}
		}
		pa := at
		ps0, pn, p1 := jrun_strat(b, n, at)
		if p1 < 0 {
			return error('journal run: short payload at byte ${at}')
		}
		if pn > jrn_run_payload_max {
			return error('journal run: a payload of ${pn} bytes is over the lane bound')
		}
		if dlen > n - p1 {
			return error('journal run: short digest at byte ${p1}')
		}
		at = p1 + dlen
		// cx-platform-store#176: a payload erased before its seal is written in the erased
		// form (its address, no text) from the start
		mut gone := false
		fk := jrun_miss_key_at(unsafe { b + ps0 }, pn)
		if a.live_on || a.erased.len > 0 {
			if pad := a.erased_frame(fk, skey, seq, body, ps0, pn) {
				d := jrn_run_digest_raw(pad, 'sha2-256', 32) or {
					return error('journal run: payload address `${pad}` has no erased form')
				}
				unsafe { a.buf.push_many(b + f0, pa - f0) }
				jrn_run_put_uv(mut a.buf, u64(jrn_run_payload_erased))
				a.buf << jrn_run_erased_sha256
				a.buf << d
				unsafe { a.buf.push_many(b + p1, dlen) }
				a.v2 = true
				gone = true
			}
		}
		unsafe {
			if !gone {
				a.buf.push_many(b + f0, at - f0)
			}
			vmemcpy(&a.head[0], b + p1, dlen)
		}
		a.hlen = dlen
		a.keys << fk
		a.count++
		a.left--
		if a.plan {
			a.take--
		}
		a.spill()
		i++
	}
}

// jrun_skip_frame — cx-platform-store#224 S2: the frame at `at` of a record read and not
// written (it belongs to the run before a planned run's first frame): its new names are taken
// into the record's name table, its digest becomes the chain hash the run starts from. Answers
// the offset past it. The checks are jrun_splice_record_in's.
fn jrun_skip_frame(mut a JrunSplice, b &u8, n int, at0 int, dlen int) !int {
	mut at := at0
	for _ in 0 .. 2 {
		niv, n1 := jrun_uvat(b, n, at)
		if n1 < 0 || niv > u64(max_i32) {
			return error('journal run: short name index at byte ${at}')
		}
		ni := int(niv)
		at = n1
		if ni > a.nat.len {
			return error('journal run: name index ${ni} past the run names (${a.nat.len})')
		}
		if ni == a.nat.len {
			s0, sl, e1 := jrun_strat(b, n, at)
			if e1 < 0 {
				return error('journal run: short name at byte ${at}')
			}
			at = e1
			a.nat << s0
			a.nlen << sl
			a.rmap << -1
			a.rgen << -1
		}
	}
	if at >= n {
		return error('journal run: short ts at byte ${at}')
	}
	tk := unsafe { b[at] }
	at++
	match tk {
		jrn_run_ts_secs, jrn_run_ts_ms {
			_, u1 := jrun_uvat(b, n, at)
			if u1 < 0 {
				return error('journal run: short ts at byte ${at}')
			}
			at = u1
		}
		jrn_run_ts_str {
			_, _, u1 := jrun_strat(b, n, at)
			if u1 < 0 {
				return error('journal run: short ts at byte ${at}')
			}
			at = u1
		}
		else {
			return error('journal run: ts kind ${tk}')
		}
	}
	_, pn, p1 := jrun_strat(b, n, at)
	if p1 < 0 {
		return error('journal run: short payload at byte ${at}')
	}
	if pn > jrn_run_payload_max {
		return error('journal run: a payload of ${pn} bytes is over the lane bound')
	}
	if dlen > n - p1 {
		return error('journal run: short digest at byte ${p1}')
	}
	unsafe { vmemcpy(&a.head[0], b + p1, dlen) }
	a.hlen = dlen
	return p1 + dlen
}

// JrunSpliceOut — a finished run object: its blob and what its ref says
struct JrunSpliceOut {
	blob      string
	first_seq int
	count     int
	head      string
	// its frames' payload filter keys, encoded in the splice's `side` at side_at (side_n bytes;
	// -1: none, a run not keyed whole)
	side_at int
	side_n  int = -1
}

// finish — the run object `a` built, compressed (it is off after)
fn (mut a JrunSplice) finish() !JrunSpliceOut {
	a.on = false
	if a.v2 && a.buf.len > 0 {
		a.buf[0] = jrn_run_version_erased // (held whole: no byte fed yet)
	}
	a.v2 = false
	blob := if a.z != unsafe { nil } {
		a.z.end(a.buf)!
	} else {
		mut raw := []u8{cap: jrun_blob_magic.len + 1 + a.buf.len}
		raw << jrun_blob_magic.bytes()
		raw << jrun_form_raw
		raw << a.buf
		unsafe { tos(raw.data, raw.len) }
	}
	a.buf.clear()
	a.blob_bytes += blob.len
	a.blob_frames += a.count
	mut sat, mut sn := 0, -1
	if a.count > 0 && a.keys.len == a.count {
		a.keys.sort()
		sat = a.side.len
		jrun_miss_side_enc_run(mut a.side, a.keys)
		sn = a.side.len - sat
	}
	return JrunSpliceOut{
		blob:      blob
		first_seq: a.first_seq
		count:     a.count
		head:      jrn_run_tag(a.algo, unsafe { (&a.head[0]).vbytes(a.hlen) })
		side_at:   sat
		side_n:    sn
	}
}

// jrun_stage_alone — nothing waits for the store's next commit: the blob put next is all
// the stage holds (a classic commit's objects keep going with their commit)
fn jrun_stage_alone(ms &MemStore) bool {
	return ms.obj_pack != unsafe { nil } && ms.enc_key_id == ''
		&& ms.obj_sink.len() == ms.obj_flushed && ms.obj_pack.pending_count() == 0
}

// jrun_blob_through — the run blob just put is appended to the active log now and let go
// (https://github.com/cx-home/v/issues/125 V8, JUDGE-125 (16)): a seal held every blob to
// its one commit, 1,392 KB of the 2,175 KB the 768,000-record row's main thread allocated
// at the middle sealing flush. The log's bytes are the ones the commit's append wrote: its
// blobs came first in it, in this order. Unsynced: the seal's commit (the lists, the
// heads, the refs that name the blobs) is the append after them in the same file, and its
// sync covers both, so the seal syncs as often as before. Until it lands no ref on disk
// names the blob and the log's run records are still the frames' home, as at any crash
// before a seal's commit.
fn jrun_blob_through(mut ms MemStore) ! {
	if !ms.obj_pack.active_on() || ms.obj_sink.len() == ms.obj_flushed {
		return // no log (the next flush writes a segment), or a blob the store holds already
	}
	upto := cxstore.persist_objects_from(mut ms.obj_pack, ms.obj_sink, ms.obj_flushed)!
	if ms.obj_pack.stage_through()! {
		ms.obj_flushed = upto
		store_cxpack_release_durable(mut ms)
	}
}

type JrunPutSeen = fn (mut MemStore)

@[inline]
fn jrun_put_note(mut ms MemStore) {
	if g_jrun_put_seen != unsafe { nil } {
		seen := unsafe { JrunPutSeen(g_jrun_put_seen) }
		seen(mut ms)
	}
}

// jrun_put_spliced — a finished run object put: its blob, and the directory's
// ref to it; its filter an entry of the seal's sidecar (`side`)
fn jrun_put_spliced(mut ms MemStore, f JrunSpliceOut, mut side []JrunSideRaw) !&JrnRunRef {
	alone := jrun_stage_alone(ms)
	key := store_put_blob_local(mut ms, f.blob)!
	if alone {
		jrun_blob_through(mut ms)!
	}
	jrun_put_note(mut ms)
	if f.side_n >= 0 {
		side << JrunSideRaw{key, f.first_seq, f.count, f.side_at, f.side_n}
	}
	return &JrnRunRef{
		first_seq: f.first_seq
		count:     f.count
		head:      f.head
		sealed:    key
	}
}

// ── the directory at open ───────────────────────────────────────────────────

// jrun_dir_load — a store's directory rebuilt from its run catalog and its
// active log's run records (empty when it holds none; none: no store by that
// id). journal_run.v's jrn_run_dir calls it for a store id it has no directory
// for, once: the answer is kept.
pub fn jrun_dir_load(store_id int) ?&JrnRunDir {
	mut ms := store_lookup(store_id) or { return none }
	return jrun_dir_load_of(mut ms, store_id)
}

// jrun_dir_load_of — jrun_dir_load of the store `ms` (its close: the registry
// no longer resolves the id)
fn jrun_dir_load_of(mut ms MemStore, store_id int) ?&JrnRunDir {
	mut d := jrun_dir_load_runs(mut ms, store_id) or { return none }
	// cx-platform-store#181: an earlier build's erased list (addresses only) covers every
	// frame present now
	jrun_erased_settle_old(mut ms, store_id, mut d)
	return d
}

fn jrun_dir_load_runs(mut ms MemStore, store_id int) ?&JrnRunDir {
	if ms.backend == 'mem' {
		return jrn_run_dir_new() // (kept: the next touch does not look again)
	}
	cat := jrun_catalog_old(mut ms) or { []JrunSealed{} }
	mut be := ms.obj_pack
	nlog := if be == unsafe { nil } { 0 } else { be.run_count() }
	mut d := jrn_run_dir_new()
	jrun_erased_load(store_id, mut d)
	if cat.len == 0 && nlog == 0 {
		return d
	}
	for c in cat {
		k := jrn_run_key(c.tenant, c.stream)
		mut st := d.streams[k] or {
			s := &JrnRunStream{}
			d.streams[k] = s
			s
		}
		st.listed = true
		st.runs << &JrnRunRef{
			first_seq: c.first_seq
			count:     c.count
			head:      c.head
			sealed:    c.key
		}
	}
	// the catalog's end of each stream: its last seq and head hash
	mut cat_end := map[string]int{}
	mut cat_head := map[string]string{}
	for k, st in d.streams {
		if st.runs.len > 0 {
			l := st.runs.last()
			cat_end[k] = l.first_seq + l.count - 1
			cat_head[k] = l.head
		}
	}
	// cx-platform-store#172: each sealed run a log record is checked against is
	// read once a stream's load (its frames' digests kept until the stream moves to
	// its next one), not once per log record: 600 sealed-in-place records of a
	// reopened store decoded the whole sealed run 600 times (3.15 GB for a 0.7 MB log)
	mut sealed_digs := map[string]&JrunDigs{}
	// cx-platform-store#224 S1: a stream's spine and the first chunk its runs were read from
	mut spines := map[string]JrunLoadSpine{}
	mut body_buf := []u8{} // the sealed runs' bodies, one at a time
	// https://github.com/cx-home/v/issues/125 S2: a record is read against the sealed run
	// through the log's own chain first (jrun_ahead_holds), the run not decoded
	mut ahead := JrunAhead{}
	// https://github.com/cx-home/v/issues/125 V11: the log's records through one window,
	// each walked for its outline where it lies
	mut recs := RunRecs{}
	if nlog > 0 {
		recs.r = be.run_records()
	}
	defer {
		recs.close()
	}
	nread := if nlog > 0 { recs.r.count() } else { 0 }
	mut run := JrnRunHead{}
	mut key_t, mut key_s, mut skey := '', '', jrn_run_key('', '')
	for i in 0 .. nlog {
		// (a run whose append is deferred is staged, after the log's own)
		mut body := if i < nread { recs.r.read(i) or { continue } } else { be.run_blob(i) or { continue } }
		jrn_run_outline(body, mut run, unsafe { &[]u8(nil) }) or { continue }
		if run.count == 0 {
			continue
		}
		if run.tenant != key_t || run.stream != key_s {
			key_t, key_s = run.tenant, run.stream
			skey = jrn_run_key(key_t, key_s)
		}
		mut st := d.streams[skey] or {
			// P6: a stream the log holds runs of is settled against its own
			// list (its sealed runs; none: never sealed), read once
			// cx-platform-store#224 S1: of a list with a spine, the chunks from the one
			// that holds this record's first seq (the log's records of a stream come in
			// seq order; an earlier one is read in below): `runs` then begins inside the
			// list (not `listed`) and the seal cuts the list there
			lst := jrun_list_open_once(mut ms, jrun_list_key(mut ms, run.tenant, run.stream)) or {
				JrunList{}
			}
			mut s := &JrnRunStream{
				listed: !lst.spined
			}
			rows, at := jrun_list_rows_from(mut ms, lst, run.first_seq) or {
				[]JrunSealed{}, 0
			}
			if lst.spined {
				spines[skey] = JrunLoadSpine{
					spine: lst.spine
					at:    at
				}
			}
			for c in rows {
				s.runs << &JrnRunRef{
					first_seq: c.first_seq
					count:     c.count
					head:      c.head
					sealed:    c.key
				}
			}
			f, e := lst.span()
			if f > 0 {
				be.run_mark_sealed() // cx-platform-store#212 P1
				cat_end[skey] = e
				cat_head[skey] = lst.last_head()
			}
			d.streams[skey] = s
			s
		}
		if mut ls := spines[skey] {
			if ls.at > 0 && run.first_seq < ls.spine[ls.at].first_seq {
				// a record before the chunks read: the ones from its chunk read in front
				jrun_load_spine_before(mut ms, mut st, mut ls, run.first_seq)
				spines[skey] = ls
			}
		}
		last := run.first_seq + run.count - 1
		if e := cat_end[skey] {
			if last <= e {
				// a record the seal holds (sealed, not yet rotated away) — unless
				// it is a later commit's re-append over a torn tail: then its
				// chain differs at its last frame from the catalog's run there
				held := jrun_ahead_holds(mut recs.r, st, skey, i, nread, run, body[run.head_at..run.head_at +
					run.dlen], mut ahead)
				if !held && ahead.moved {
					// the walk read on in the load's window: the record again
					body = recs.r.read(i) or { continue }
				}
				if held || jrun_sealed_holds(ms, st, skey, last, run.algo, body[run.head_at..run.head_at +
					run.dlen], mut sealed_digs, mut body_buf) {
					// cx-platform-store#154 P19c: the log keeps it twice; its
					// bytes are dead, so the last close seals and rotates
					be.run_dead_mark(i)
					continue
				}
			} else if run.first_seq <= e && jrun_frame_hash_is(body, e, cat_head[skey]) {
				// spans the catalog's end with the same chain: the sealed runs
				// stop where this one starts (its frames are the same)
				jrun_cut_before(mut st, run.first_seq, run.prev_hash)
				d.f1_let_go()
			}
		}
		// P3's rule: a later run holds the seqs it overlaps
		for st.runs.len > 0 && st.runs.last().first_seq >= run.first_seq {
			st.runs.pop()
		}
		if st.runs.len > 0 {
			mut l := st.runs.last()
			if l.first_seq + l.count > run.first_seq {
				l.count = run.first_seq - l.first_seq
				l.head = run.prev_hash
				l.run = unsafe { nil }
				d.f1_let_go()
			}
		}
		st.runs << &JrnRunRef{
			first_seq: run.first_seq
			count:     run.count
			head:      run.head_hash(body)
			log:       i
		}
	}
	if cat.len == 0 {
		// P6: the directory holds only streams with runs not yet sealed (a
		// store in P5's form keeps its catalog's streams until its next seal
		// writes their lists)
		mut gone := []string{}
		for k, st in d.streams {
			if st.runs.all(it.sealed != '') {
				gone << k
			}
		}
		for k in gone {
			d.streams.delete(k)
		}
		if gone.len > 0 {
			jrun_dir_streams_compact(mut d)
		}
	}
	return d
}

// RunRecs — the log's run records' reader of one directory load (closed at its end)
struct RunRecs {
mut:
	r cxstore.RunRecords
}

fn (mut x RunRecs) close() {
	x.r.close()
}

// JrunDigs — one sealed run's frame digests (jrun_sealed_holds)
@[heap]
struct JrunDigs {
mut:
	key  string // the run blob's address
	ok   bool   // the blob was read
	head JrnRunHead
	b    []u8
}

// jrun_sealed_holds — the chain hash the stream's runs hold at `seq` is the log record's
// digest `dg` of `algo` (false: another, or none). `memo` keeps, a stream, the digests of the
// sealed run last asked for (cx-platform-store#172: a blob is read once for the records that
// lie in it, not once per log record; the log holds a stream's records in seq order); `buf`
// is the bodies' one buffer.
fn jrun_sealed_holds(ms &MemStore, st &JrnRunStream, k string, seq int, algo string, dg []u8, mut memo map[string]&JrunDigs, mut buf []u8) bool {
	for r in st.runs {
		if seq >= r.first_seq && seq < r.first_seq + r.count {
			if seq == r.first_seq + r.count - 1 && r.head != '' {
				return jrn_run_tag_is(r.head, algo, dg)
			}
			if r.sealed == '' {
				return false
			}
			mut m := memo[k] or {
				n := &JrunDigs{}
				memo[k] = n
				n
			}
			if m.key != r.sealed {
				m.key = r.sealed
				m.ok = jrun_sealed_digs(ms, r.sealed, mut m, mut buf)
			}
			i := (seq - r.first_seq) * m.head.dlen
			return m.ok && algo == m.head.algo && i >= 0 && i + dg.len <= m.b.len
				&& unsafe { vmemcmp(&u8(m.b.data) + i, dg.data, dg.len) } == 0
		}
	}
	return false
}

// jrun_sealed_digs — the sealed run `key`'s frame digests into `m` (false: the blob did not read)
fn jrun_sealed_digs(ms &MemStore, key string, mut m JrunDigs, mut buf []u8) bool {
	g_jrun_sealed_reads++
	m.b.clear()
	raw := store_get_blob_local_view(ms, key) or { return false }
	jrun_blob_decode_into(raw, mut buf) or { return false }
	jrn_run_outline(buf, mut m.head, &m.b) or { return false }
	return true
}

// jrun_frame_hash_is — the frame of seq `seq` of the run `body` holds the chain hash `tag`
// (https://github.com/cx-home/v/issues/125 S2: its digest found where it lies, no list of the
// run's digests made)
fn jrun_frame_hash_is(body []u8, seq int, tag string) bool {
	mut h := JrnRunHead{
		want_seq: seq
	}
	jrn_run_outline(body, mut h, unsafe { &[]u8(nil) }) or { return false }
	return seq > 0 && h.want_at >= 0
		&& jrn_run_tag_is(tag, h.algo, body[h.want_at..h.want_at + h.dlen])
}

// JrunAhead — what jrun_ahead_holds keeps from ask to ask: the stretch of one stream's
// records it last read as held (https://github.com/cx-home/v/issues/125 S2)
struct JrunAhead {
mut:
	moved bool       // the last ask read records past the one asked about
	h     JrnRunHead // the outline of the record it reads
	dg    []u8       // the chain hash the record before ends with
	// held: the records of stream `skey` after log record `lo` up to `hi` (not included) end
	// inside the run that ends at seq `end`, and the log's chain there is the run's
	skey string
	lo   int = -1
	hi   int = -1
	end  int
	// no answer (cx-platform-store#217): the walk from log record `no_lo` of stream `no_skey`
	// toward the run that ends at seq `no_end` stopped at record `no_hi` (a chain that breaks,
	// a head that differs, or the log's end at nread) with no answer; a record of the stream
	// between the two, asked about for the same run, walks over the same records to the same
	// stop: no answer either, nothing read
	no_skey string
	no_lo   int = -1
	no_hi   int = -1
	no_end  int
}

// jrun_ahead_holds — whether log record `i` (outline `h`, its last frame's digest `dg`, of the
// stream `skey`) holds what the stream's runs hold at its last seq, read through the log's
// own chain: the stream's next records in the log, each linked to the one before it (its first
// seq the next, its prev hash the one before's last), reach the end of the run that holds the
// record's last seq, and the chain hash there is that run's head. A frame's chain hash
// covers its seq and the one before it, so the record's last frame is the run's frame there
// too; and every record walked over is held with it (kept in `a` for the next asks). False is
// no answer: jrun_sealed_holds reads the run (a run with no head, a chain that breaks — a
// later commit's re-append over a torn tail —, the log's end, or a hash that differs).
// cx-platform-store#172's read of the whole sealed run allocated its blob, its body and
// its digests (1.4 B a byte of the log a seal took, 4.19 MB in the row at 96,000). The
// records are read through the load's own reader `rr` (its one window): after an ask that
// read on (`a.moved`), the record asked about is no longer in it.
fn jrun_ahead_holds(mut rr cxstore.RunRecords, st &JrnRunStream, skey string, i int, nread int, h &JrnRunHead, dg []u8, mut a JrunAhead) bool {
	a.moved = false
	last := h.first_seq + h.count - 1
	mut end := 0
	mut head := ''
	for r in st.runs {
		if last >= r.first_seq && last < r.first_seq + r.count {
			if r.sealed != '' {
				end = r.first_seq + r.count - 1
				head = r.head
			}
			break
		}
	}
	if head == '' || end <= last {
		// no sealed run there with a head past it (one ending at `last` is jrun_sealed_holds'
		// own compare; a run of the log itself, or a catalog row with no run object, holds no
		// record before its end for it either)
		return false
	}
	if a.skey == skey && i > a.lo && i < a.hi && end == a.end {
		return true
	}
	if a.no_skey == skey && i > a.no_lo && i < a.no_hi && end == a.no_end {
		return false
	}
	if i + 1 >= nread {
		return false
	}
	a.dg.clear()
	a.dg << dg
	a.moved = true
	mut plast := last
	for j in i + 1 .. nread {
		b := rr.read(j) or { return a.no_answer(skey, i, j, end) }
		g_jrun_ahead_reads++
		a.h.want_seq = end
		jrn_run_outline(b, mut a.h, unsafe { &[]u8(nil) }) or { return a.no_answer(skey, i, j, end) }
		if a.h.count == 0 || a.h.tenant != h.tenant || a.h.stream != h.stream {
			continue
		}
		if a.h.algo != h.algo || a.h.first_seq != plast + 1
			|| !jrn_run_tag_is(a.h.prev_hash, h.algo, a.dg) {
			return a.no_answer(skey, i, j, end)
		}
		xlast := a.h.first_seq + a.h.count - 1
		if xlast >= end {
			if a.h.want_at < 0
				|| !jrn_run_tag_is(head, h.algo, b[a.h.want_at..a.h.want_at + a.h.dlen]) {
				return a.no_answer(skey, i, j, end)
			}
			a.skey, a.lo, a.hi, a.end = skey, i, j, end
			return true
		}
		plast = xlast
		a.dg.clear()
		unsafe { a.dg.push_many(&u8(b.data) + a.h.head_at, a.h.dlen) }
	}
	return a.no_answer(skey, i, nread, end)
}

// no_answer — the walk from record `lo` stopped at record `hi` with no answer (kept for the
// records between them); false
fn (mut a JrunAhead) no_answer(skey string, lo int, hi int, end int) bool {
	a.no_skey, a.no_lo, a.no_hi, a.no_end = skey, lo, hi, end
	return false
}

// jrun_cut_before — the stream's runs end before `seq`
fn jrun_cut_before(mut st JrnRunStream, seq int, prev string) {
	for st.runs.len > 0 && st.runs.last().first_seq >= seq {
		st.runs.pop()
	}
	if st.runs.len > 0 {
		mut l := st.runs.last()
		if l.first_seq + l.count > seq {
			l.count = seq - l.first_seq
			l.head = prev
			l.run = unsafe { nil }
		}
	}
}

// jrun_lane_on — the run lane is on (journal_run.v's switch)
fn jrun_lane_on() bool {
	return g_jrn_run_lane
}

// store_jrun_open_runs — a store that holds runs keeps its runs on at open
// whatever the lane's switch: every log it writes stays v6, which a binary that
// does not know runs refuses by its magic (the capability: such a binary never
// opens a store whose entries are in run objects or run records and misreads
// it). A store holds runs when its catalog names run objects, its log holds run
// records, or its log is already v6 (a lane-on store's log, runs or none).
fn store_jrun_open_runs(mut ms MemStore) {
	if ms.obj_pack == unsafe { nil } || ms.enc_key_id != '' {
		return
	}
	mut on := ms.obj_pack.run_count() > 0
	if !on {
		if _ := store_alias(ms, jrun_catalog_alias) {
			on = true
		}
	}
	if !on {
		on = ms.obj_pack.log_magic() == jrun_log_magic6
	}
	if on {
		ms.obj_pack.set_runs_on(true)
		ms.obj_pack.set_runs_seal(true)
	}
}
