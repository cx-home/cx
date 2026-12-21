@[has_globals]
module store

// journal_run_seal_bg.v — the run lane's seal OFF the appending thread
// (cx-platform-store#151 P12 jrn-seal-background, ADDENDUM 5b).
//
// The seal (journal_run_seal.v, P5 + P9) ran on the appending thread at the end
// of a flush: it spliced and compressed every run record of the active log
// under the op-lock. Here the op-lock holder only SNAPSHOTS: for each stream of
// the directory, the prefix of its runs that are sealed already or in the log
// (the log's first n run records, every one flushed), and a reader of those n
// records that holds their locations and its own descriptor (cxstore
// run_records_detached). A worker splices and compresses them into run blobs
// and hashes each blob, with no lock and no MemStore.
//
// The next flush ADOPTS a finished job (store_jrun_bg_stage, before its
// flush_at): the blobs, each stream's head and the catalog are staged into
// that flush's own commit. Once the commit is durable (store_jrun_seal_flushed)
// the directory's prefix becomes the job's sealed refs, the backend forgets the
// log's first n run records (runs_sealed_prefix) and every later ref's log
// index moves down by n. A job is adopted only if the store is as it was: the
// same directory, each stream's runs still starting with the snapshot's refs,
// the log the same file with the same first n records (same_prefix); else it
// is dropped and the records stay in the log (nothing is lost: they seal
// next time). Close-time and explicit seals (store_jrun_seal) join it first.
//
// Crash order is the synchronous seal's: until the adopting commit is durable
// the log's run records are the only home of the frames; after it, both the
// run objects and the records are on disk until the log's rotation, and an
// open drops the log's copy of frames the catalog holds (jrun_dir_load).
//
// One job a store at a time. The registry is keyed by the store's address and
// guarded by its own lock; begin, adopt and join run under the store's
// op-lock (the flush's caller's), the worker under none.
import crypto.sha256
import cxstore
import os
import sync
import sync.stdatomic
import time

const g_jrun_bg_lock = &sync.Mutex(sync.new_mutex())

__global (
	g_jrun_bg_jobs map[u64]&JrunBgJob
	// READ: background seals adopted, and their time: the worker's (off the
	// op-lock) and the adoption's (on it: the staging + the install)
	g_jrun_bg_seals    u64
	g_jrun_bg_work_ns  u64
	g_jrun_bg_adopt_ns u64
	// READ (cx-platform-store#197 P5): the log record bytes the adopted jobs sealed
	g_jrun_bg_raw u64
	// background seals dropped at adoption (the store changed under them)
	g_jrun_bg_dropped u64
	// cx-platform-store#186: the jobs dropped for a take-back since their begin
	g_jrun_bg_undo_drops u64
)

// one run of a snapshotted stream prefix: a sealed ref kept as it is, or a log
// record to splice (its index and frame count copied under the op-lock)
struct JrunBgItem {
	ref    &JrnRunRef = unsafe { nil }
	log    int
	count  int
	sealed bool
	// cx-platform-store#224 S2: the chain hash after the record (its ref's head, copied under the
	// directory's lock): the pool's plan reads where a run object ends by it
	head string
}

// a run of the job's output for a stream: a kept sealed ref, or a new run
// object (its blob, the blob's SHA-256 and what its ref says)
struct JrunBgOut {
	keep      &JrnRunRef = unsafe { nil }
	digest    []u8
	first_seq int
	count     int
	head      string
	// cx-platform-store#176 / #180: its frames' payload filter keys, encoded in the job's
	// `side` at side_at (side_n bytes; -1: none)
	side_at int
	side_n  int = -1
mut:
	blob string // let go once the adoption has put it
}

@[heap]
struct JrunBgStream {
	key   string
	items []JrunBgItem
mut:
	out []JrunBgOut
	// the refs the adoption made (staged; installed once the commit is durable)
	refs []&JrnRunRef
}

@[heap]
struct JrunBgJob {
	ms_addr u64
	ids     []int
	dir     &JrnRunDir = unsafe { nil }
	n       int // the log's run records the job seals (its first n)
	z_frame f64
	// cx-platform-store#176: the store held an erasure when the job began: the worker writes
	// an erased payload's frames in the erased form (one erased after it is sealed is
	// re-sealed by the store compaction). cx-platform-store#186: the worker reads the
	// directory's own erased set (job.dir, under its read lock, a frame at a time), not a copy
	// taken here — a copy at each job grew with the deletes ever made.
	erased_on bool
	// cx-platform-store#186: the directory's take-back count (JrnRunDir.erased_undo) at the
	// begin; a moved count at the stage drops the job (it may have read a pending erasure)
	undo0 u64
mut:
	// cx-platform-store#180: the job's runs' filter keys, encoded (JrunBgOut.side_at)
	side []u8
	rr          cxstore.RunRecords
	streams     []&JrunBgStream
	done        u64
	err         string
	ns          u64
	// cx-platform-store#186: the bytes the worker thread allocated (gc_thread_allocated)
	alloc       u64
	staged      bool // the adoption's blobs + catalog are in the store's next commit
	// cx-platform-store#197 P5: the stage runs (it holds the directory's read lock while it puts
	// the seal's blobs): an op's end adopts nothing then (store_jrun_op_adopt)
	staging bool
	blob_bytes  i64
	blob_frames i64
	raw         i64 // cx-platform-store#197 P5: the log record bytes the worker read
	// cx-platform-store#224 S2: the seal bounds the job took (more than one: a behind worker's
	// job, sealed by the pool; a test sets it)
	bounds int = 1
	runs        int // cx-platform-store#224 S2: the new run objects the worker made
}

// a store's registry entry: its job in flight, and whether a job was adopted
// since the last join (jrun_seal_bg_join answers it)
fn jrun_bg_get(ms &MemStore) &JrunBgJob {
	mut l := unsafe { g_jrun_bg_lock }
	l.@lock()
	j := g_jrun_bg_jobs[u64(voidptr(ms))] or { unsafe { nil } }
	l.unlock()
	return j
}

fn jrun_bg_set(ms &MemStore, j &JrunBgJob) {
	mut l := unsafe { g_jrun_bg_lock }
	l.@lock()
	if j == unsafe { nil } {
		if u64(voidptr(ms)) in g_jrun_bg_jobs && stdatomic.load_u64(&g_jrun_bg_live) > 0 {
			stdatomic.sub_u64(&g_jrun_bg_live, 1)
		}
		// cx-platform-store#191: V's map delete zeroes the key and leaves the value word in the
		// map's dense array, where the collector reads it: the slot is cleared first, so the
		// job let go (its blobs, its streams) is garbage
		k := u64(voidptr(ms))
		if k in g_jrun_bg_jobs {
			g_jrun_bg_jobs[k] = unsafe { nil }
			g_jrun_bg_jobs.delete(k)
		}
	} else {
		g_jrun_bg_jobs[u64(voidptr(ms))] = j
	}
	l.unlock()
}

// the stores whose last job was adopted and not yet answered by a join
__global g_jrun_bg_adopted map[u64]bool

fn jrun_bg_mark_adopted(ms &MemStore, on bool) bool {
	mut l := unsafe { g_jrun_bg_lock }
	l.@lock()
	k := u64(voidptr(ms))
	was := g_jrun_bg_adopted[k] or { false }
	if on {
		g_jrun_bg_adopted[k] = true
	} else {
		g_jrun_bg_adopted.delete(k)
	}
	l.unlock()
	return was
}

// the seal on the flush, P5's way (CX_JRN_SEAL_SYNC=1, read once; a test sets
// it): -1 not read yet, 0 background, 1 on the flush
__global g_jrun_seal_sync = i8(-1)

fn jrun_seal_sync() bool {
	if g_jrun_seal_sync < 0 {
		g_jrun_seal_sync = if os.getenv('CX_JRN_SEAL_SYNC') == '' { i8(0) } else { i8(1) }
	}
	return g_jrun_seal_sync == 1
}

// store_jrun_bg_ok — this store seals its runs in the background (a writable
// local pack store; CX_JRN_SEAL_SYNC=1 keeps the seal on the flush, P5's way)
fn store_jrun_bg_ok(ms &MemStore) bool {
	return ms.obj_pack != unsafe { nil } && !ms.read_only && ms.root != '' && !jrun_seal_sync()
}

// jrun_seal_bg_begin — start a background seal of the log's run records (caller
// holds the op-lock, between flushes). Answers whether a job started: not when
// one is in flight, the log holds no run records, or the store is not
// registered.
fn jrun_seal_bg_begin(mut ms MemStore) bool {
	if jrun_bg_get(ms) != unsafe { nil } || !store_jrun_holding(ms) {
		return false
	}
	mut job := jrun_bg_snapshot(mut ms) or { return false }
	jrun_bg_set(ms, job)
	stdatomic.add_u64(&g_jrun_bg_live, 1)
	spawn jrun_bg_run(mut job)
	return true
}

// jrun_bg_snapshot — the job a background seal begins with (op-lock held): the log's published
// run records of each stream and a reader of them; none when there is nothing to seal
fn jrun_bg_snapshot(mut ms MemStore) ?&JrunBgJob {
	ids := jrun_store_ids(ms)
	if ids.len == 0 {
		return none
	}
	be := ms.obj_pack
	// the log's PUBLISHED runs only (RULING design-store151d 19:20 (3)): a
	// deferred append's runs (P24X) are staged, not in the log the job's
	// reader holds — they stay for the next seal
	mut n := be.run_log_base()
	if n == 0 {
		return none
	}
	// cx-platform-store#212 P1: a log that came due late holds many seals' worth; a job takes
	// one (one job of 4 MB cost 3.3 MB of peak, four of 1 MB none).
	// cx-platform-store#224 S2 (DESIGN-224 re-plan (a), issuecomment-7881755372): a log holding
	// jrun_pool_width() bounds or more (the worker is behind) gives the job that many bounds, so
	// its pool has runs to share (one bound is ~3 runs); with less a job stays at one bound
	// (re-plan (b): only past jrun_pool_at() of unsealed runs, so a worker a little behind makes
	// no helper state)
	mut bounds := 1
	// cx-platform-store#226 S6 (design-store226b 13:28 ET 12-20): over the cap the job is eager
	// only in its trigger: it takes the pool's normal size (pool width x one seal bound) with no
	// jrun_pool_at() threshold (a whole-rest job held ~26 MB of blobs to its install: S5's P red)
	if be.log_file_over() && jrun_pool_width() > 1 && be.run_log_bytes() > 2 * jrun_seal_bytes() {
		bounds = jrun_pool_width()
		g_jrun_cap_eager_jobs++
		n = be.run_prefix_of(i64(bounds) * jrun_seal_bytes())
	} else if jrun_seal_late() && be.run_log_bytes() > 2 * jrun_seal_bytes() {
		w := jrun_pool_width()
		if w > 1 && be.run_log_bytes() >= i64(w) * jrun_seal_bytes()
			&& be.run_log_bytes() >= jrun_pool_at() {
			bounds = w
		}
		n = be.run_prefix_of(i64(bounds) * jrun_seal_bytes())
	}
	mut dir := jrn_run_dir(ids[0], true)
	mut streams := []&JrunBgStream{}
	mut logs := 0
	dir.mu.rlock()
	erased_on := dir.erased.len > 0
	undo0 := dir.erased_undo
	mut keys := dir.streams.keys()
	keys.sort()
	for k in keys {
		st := dir.streams[k] or { continue }
		mut items := []JrunBgItem{cap: st.runs.len}
		mut any := false
		for r in st.runs {
			if r.sealed != '' {
				items << JrunBgItem{
					ref:    r
					sealed: true
				}
				continue
			}
			if r.log < 0 || r.log >= n {
				break // staged (a commit not flushed yet): it and what follows stay
			}
			items << JrunBgItem{
				ref:   r
				log:   r.log
				count: r.count
				head:  r.head
			}
			any = true
			logs++
		}
		if any {
			streams << &JrunBgStream{
				key:   k
				items: items
			}
		}
	}
	dir.mu.runlock()
	if logs == 0 {
		return none
	}
	return &JrunBgJob{
		bounds:  bounds
		ms_addr: u64(voidptr(ms))
		ids:     ids
		dir:     dir
		n:       n
		z_frame: g_jrun_z_frame
		erased_on: erased_on
		undo0:     undo0
		rr:      be.run_records_detached(n)
		streams: streams
	}
}

// READ only in the product (cx-platform-store#186's ordering seam): a test sets it to 1 to
// hold a background seal's worker at its start until an erase lets it go (g_jrun_erase_mid)
__global g_jrun_bg_hold = u64(0)

fn jrun_bg_run(mut job JrunBgJob) {
	for stdatomic.load_u64(&g_jrun_bg_hold) != 0 {
		time.sleep(50 * time.microsecond)
	}
	t0 := time.sys_mono_now()
	a0 := gc_thread_allocated()
	jrun_bg_work(mut job) or { job.err = err.msg() }
	job.rr.close()
	job.alloc = gc_thread_allocated() - a0
	job.ns = time.sys_mono_now() - t0
	stdatomic.store_u64(&job.done, 1)
}

// jrun_bg_work — the worker: each stream's prefix spliced into run objects as
// store_jrun_seal splices them (P9), each blob hashed. No lock, no MemStore.
// cx-platform-store#224 S2: a job of more than one seal bound (a behind worker's) hands its run
// objects to a pool of jrun_pool_width() threads (jrun_bg_pool); a plan the splice refuses seals
// here alone.
fn jrun_bg_work(mut job JrunBgJob) ! {
	if job.bounds > 1 && jrun_pool_width() > 1 && jrun_bg_pool(mut job) {
		return
	}
	jrun_bg_work_one(mut job)!
}

// jrun_bg_work_one — the seal's runs, one after the other on the job's own thread
fn jrun_bg_work_one(mut job JrunBgJob) ! {
	job.runs = 0
	job.raw = 0
	mut acc := jrun_splice_new()
	defer {
		acc.free()
	}
	// cx-platform-store#186: the directory's own erased set, read under its lock (no copy)
	acc.live = job.dir
	acc.live_on = job.erased_on
	mut fin := []JrunSpliceOut{}
	for mut s in job.streams {
		mut raw := i64(0)
		mut nf := i64(0)
		for it in s.items {
			if !it.sealed {
				raw += job.rr.read_len(it.log)
				nf += it.count
			}
		}
		job.raw += raw
		if nf > 0 {
			acc.per_frame = if job.z_frame > 0 {
				job.z_frame * 1.06
			} else {
				f64(raw) / f64(nf) * 0.3
			}
			acc.left = int(nf)
		}
		mut out := []JrunBgOut{cap: s.items.len}
		for it in s.items {
			if it.sealed {
				if acc.on {
					out << jrun_bg_out(acc.finish()!)
				}
				out << JrunBgOut{
					keep: it.ref
				}
				continue
			}
			body := job.rr.read(it.log)!
			jrun_splice_record(mut acc, mut fin, body, it.count)!
			for f in fin {
				out << jrun_bg_out(f)
			}
			fin.clear()
		}
		if acc.on {
			out << jrun_bg_out(acc.finish()!)
		}
		for o in out {
			if o.keep == unsafe { nil } {
				job.runs++
			}
		}
		s.out = out
	}
	job.blob_bytes = acc.blob_bytes
	job.blob_frames = acc.blob_frames
	job.side = acc.side
}

fn jrun_bg_out(f JrunSpliceOut) JrunBgOut {
	view := unsafe { f.blob.str.vbytes(f.blob.len) }
	return JrunBgOut{
		blob:      f.blob
		digest:    sha256.sum256(view)
		first_seq: f.first_seq
		count:     f.count
		head:      f.head
		side_at:   f.side_at
		side_n:    f.side_n
	}
}

// jrun_bg_fits — the store is as the job snapshotted it (op-lock held): the
// same ids and directory, each stream's runs starting with the job's refs,
// the log the same file with the same first n run records
fn jrun_bg_fits(ms &MemStore, job &JrunBgJob) bool {
	if ms.obj_pack == unsafe { nil } || !job.rr.same_prefix(ms.obj_pack) {
		return false
	}
	ids := jrun_store_ids(ms)
	if ids != job.ids {
		return false
	}
	dir := jrn_run_dir(ids[0], false)
	if dir == unsafe { nil } || voidptr(dir) != voidptr(job.dir) {
		return false
	}
	for s in job.streams {
		st := dir.streams[s.key] or { return false }
		if st.runs.len < s.items.len {
			return false
		}
		for i, it in s.items {
			if voidptr(st.runs[i]) != voidptr(it.ref) {
				return false
			}
		}
	}
	return true
}

fn jrun_bg_drop(mut ms MemStore, job &JrunBgJob) {
	jrun_bg_set(ms, unsafe { nil })
	g_jrun_bg_dropped++
}

// store_jrun_bg_stage — a finished background seal's run blobs, heads and
// catalog staged into the commit the caller flushes next (op-lock held). A
// job that failed, or whose store changed under it, is dropped (its records
// stay in the log). Staged once: a flush that fails leaves it staged.
fn store_jrun_bg_stage(mut ms MemStore) ! {
	mut job := jrun_bg_get(ms)
	if job == unsafe { nil } || job.staged || stdatomic.load_u64(&job.done) == 0 {
		return
	}
	t0 := time.sys_mono_now()
	defer {
		g_jrun_bg_adopt_ns += time.sys_mono_now() - t0
	}
	if job.err != '' || !jrun_bg_fits(ms, job) {
		jrun_bg_drop(mut ms, job)
		return
	}
	// an append a group-commit leader deferred is published first (the adopting flush's own
	// first step): its objects leave the stage
	ms.obj_pack.leadio_settle()!
	job.staging = true
	defer {
		job.staging = false
	}
	mut dir := job.dir
	dir.mu.rlock()
	// cx-platform-store#186: a take-back since the begin (jrun_unerase, a lowered position)
	// may have been read by the worker as an erasure: the job is dropped, its records stay
	// in the log and seal again. The erase and its take-back run under the op lock, which the
	// stage holds, so none is half done here.
	if job.erased_on && dir.erased_undo != job.undo0 {
		dir.mu.runlock()
		jrun_bg_drop(mut ms, job)
		g_jrun_bg_undo_drops++
		return
	}
	// each stream's refs once the job is in: kept sealed refs and the new run
	// objects' (their blobs put)
	mut failed := ''
	mut side := []JrunSideRaw{} // cx-platform-store#176: the adopting commit's sidecar
	for mut s in job.streams {
		mut refs := []&JrnRunRef{cap: s.out.len}
		for i, o in s.out {
			if o.keep != unsafe { nil } {
				refs << o.keep
				continue
			}
			alone := jrun_stage_alone(ms)
			key := store_put_blob_named(mut ms, o.blob, o.digest) or {
				failed = err.msg()
				break
			}
			s.out[i].blob = ''
			if alone {
				// https://github.com/cx-home/v/issues/125 V8: as the foreground seal's
				jrun_blob_through(mut ms) or {
					failed = err.msg()
					break
				}
			}
			jrun_put_note(mut ms)
			if o.side_n >= 0 {
				side << JrunSideRaw{key, o.first_seq, o.count, o.side_at, o.side_n}
			}
			refs << &JrnRunRef{
				first_seq: o.first_seq
				count:     o.count
				head:      o.head
				sealed:    key
			}
		}
		if failed != '' {
			break
		}
		s.refs = refs
	}
	// each job stream's list (its sealed runs once the job is in) and head
	// (P6 jrn-dir-window: a list a stream, no store-wide catalog; a store in
	// P5's form writes every stream's list here and deletes its catalog)
	conv_key := store_alias(ms, jrun_catalog_alias) or { '' }
	mut lists := []JrunListOut{}
	mut heads := []JrunSealed{}
	if failed == '' {
		mut by := map[string]int{}
		for i, s in job.streams {
			by[s.key] = i
		}
		mut keys := dir.streams.keys()
		keys.sort()
		for k in keys {
			ts := k.split_nth('\x00', 2)
			refs := if i := by[k] {
				job.streams[i].refs
			} else {
				st := dir.streams[k] or { continue }
				st.runs.filter(it.sealed != '')
			}
			injob := k in by
			if injob || conv_key != '' {
				listed := if st := dir.streams[k] { st.listed } else { false }
				lists << JrunListOut{
					tenant: ts[0]
					stream: ts[1]
					rows:   jrun_list_rows_of(ts[0], ts[1], refs)
					whole:  listed || conv_key != ''
				}
			}
			if _ := by[k] {
				if refs.len > 0 {
					last := refs.last()
					heads << JrunSealed{
						tenant:    ts[0]
						stream:    ts[1]
						first_seq: last.first_seq + last.count - 1
						head:      last.head
					}
				}
			}
		}
	}
	dir.mu.runlock()
	if failed != '' {
		jrun_bg_drop(mut ms, job)
		return error('journal run background seal: ${failed}')
	}
	for h in heads {
		jrun_seal_head(mut ms, h)!
	}
	for l in lists {
		jrun_seal_list(mut ms, l)!
	}
	jrun_miss_side_put_raw(mut ms, side, job.side)
	if conv_key != '' {
		store_alias_delete_local(mut ms, jrun_catalog_alias)
		store_delete_local(mut ms, conv_key)
	}
	// the adopting commit writes these; the flush must not skip it
	ms.flush_dirty = true
	job.staged = true
}

// store_jrun_bg_install — the staged job's commit is durable (op-lock held):
// the directory takes its refs, the backend forgets the log's first n run
// records and every later ref's log index moves down by n. Answers whether it
// installed one.
fn store_jrun_bg_install(mut ms MemStore) bool {
	mut job := jrun_bg_get(ms)
	if job == unsafe { nil } || !job.staged {
		return false
	}
	t0 := time.sys_mono_now()
	defer {
		g_jrun_bg_adopt_ns += time.sys_mono_now() - t0
	}
	jrun_bg_set(ms, unsafe { nil })
	if !jrun_bg_fits(ms, job) {
		// the catalog is durable but the store moved: the directory reloads
		// from the catalog and the log (an open's rule), the records stay
		for id in jrun_store_ids(ms) {
			jrn_run_dir_drop(id)
		}
		g_jrun_bg_dropped++
		return false
	}
	n := job.n
	mut dir := job.dir
	dir.mu.lock()
	mut by := map[string]int{}
	for i, s in job.streams {
		by[s.key] = i
	}
	for k in dir.streams.keys() {
		mut st := dir.streams[k] or { continue }
		mut from := 0
		if i := by[k] {
			s := job.streams[i]
			mut runs := []&JrnRunRef{cap: s.refs.len + st.runs.len - s.items.len}
			runs << s.refs
			runs << st.runs[s.items.len..]
			from = s.refs.len
			st.runs = runs
		}
		for r in st.runs[from..] {
			if r.sealed == '' && r.log >= 0 {
				mut m := unsafe { r }
				m.log -= n
			}
		}
	}
	ms.obj_pack.runs_sealed_prefix(n)
	dir.mu.unlock()
	// the window (P6): a job stream whose runs are all sealed now leaves the
	// directory (an append since the snapshot keeps it in)
	jrun_dir_evict(mut dir, job.streams.map(it.key))
	for id in job.ids[1..] {
		jrn_run_dir_drop(id)
	}
	if job.blob_frames > 0 {
		g_jrun_z_frame = f64(job.blob_bytes) / f64(job.blob_frames)
	}
	g_jrun_bg_seals++
	g_jrun_bg_runs += u64(job.runs)
	g_jrun_bg_work_ns += job.ns
	g_jrun_bg_raw += u64(job.raw)
	jrun_bg_mark_adopted(ms, true)
	return true
}

// store_jrun_bg_flush_pre — the flush's first step (cx-platform-store#151 P12,
// store_cxpack_flush): a finished background seal staged into its commit
fn store_jrun_bg_flush_pre(mut ms MemStore) ! {
	if ms.obj_pack == unsafe { nil } {
		return
	}
	store_jrun_bg_stage(mut ms)!
}

// store_jrun_seal_flushed — the flush's last step (store_cxpack_flush, after
// its flush_at): a staged background seal is installed; a log due to seal
// starts a background seal (no job in flight), or seals on the flush where the
// store does not seal in the background. Answers whether the log's runs are
// all sealed by it (the caller's rotation may go).
fn store_jrun_seal_flushed(mut ms MemStore) !bool {
	if ms.obj_pack == unsafe { nil } {
		return false
	}
	installed := store_jrun_bg_install(mut ms)
	ms.obj_pack.pack_active_log_note()
	if !store_jrun_bg_ok(ms) {
		return store_jrun_seal_due(ms) && store_jrun_seal(mut ms)!
	}
	if installed && !store_jrun_holding(ms) {
		ms.obj_pack.run_seal_due()
		return true
	}
	// a log due to rotate (its objects or bytes past their bound): the job
	// installed its first n records, but those appended while it ran keep the
	// log holding, and a holding log does not rotate — under steady appends it
	// never would. They seal here, on this flush: one job's worth of records,
	// and only when the log is due (P12 (4)).
	// cx-platform-store#212 P1: a late log's backlog goes on in the background instead
	if jrun_steady() {
		// cx-platform-store#197 P5 (DESIGN-197 + design-store216d 09:16 ET 12-17, choice (b)):
		// after a job installs on a log due to rotate, a rest under one seal bound seals here
		// and the log rotates (the worker keeps up: one small seal a rotation); a larger rest
		// goes to the next job, begun below at once, and the log grows until a later install
		// finds the rest under the bound. Past jrun_steady_max() bytes of unsealed runs (the
		// worker is behind) the appending thread seals every one, as before P5.
		// cx-platform-store#226 S5 (design-store226b, issuecomment-7891458292): a rotation costs the
		// appending thread a small seal. While the log's file is over its cap the background seals
		// are eager (the next job begins at each install, on the pool at its normal size:
		// jrun_bg_snapshot, S6), so the rest shrinks job by job; after an install the rest seals on the
		// flush once it is at most jrun_cap_rest_max (8 MiB) and the log rotates. The hard backstop
		// (two caps: 1 GiB, S6) seals whatever the rest, joining a checkpoint in flight
		// first (S1b) and the job in flight (store_jrun_seal), so the file stays bounded.
		over := ms.obj_pack.log_file_over()
		jrun_cap_over_note(over)
		if over && ms.obj_pack.log_file_over_hard() && store_jrun_holding(ms) {
			if ms.ckpt_job != unsafe { nil } {
				store_ckpt_join(mut ms)
				g_jrun_cap_ckpt_joins++
			}
			g_jrun_cap_hard_seals++
			g_jrun_cap_seals++
			jrun_cap_rest_note(ms.obj_pack.run_live_bytes())
			return jrun_cap_seal_timed(mut ms)!
		}
		if ms.ckpt_job == unsafe { nil } {
			if ms.obj_pack.run_log_bytes() > jrun_steady_max() {
				g_jrun_steady_seals++
				return store_jrun_seal(mut ms)!
			}
			if installed && (ms.obj_pack.seal_is_due() || over) {
				rest := ms.obj_pack.run_live_bytes()
				if rest < jrun_rest_bound() {
					g_jrun_rest_seals++
					if rest > g_jrun_rest_max {
						g_jrun_rest_max = rest
					}
					return store_jrun_seal(mut ms)!
				}
				if over && rest <= jrun_cap_rest_max {
					g_jrun_cap_seals++
					jrun_cap_rest_note(rest)
					return jrun_cap_seal_timed(mut ms)!
				}
			}
		}
	} else if installed && ms.obj_pack.seal_is_due() && ms.ckpt_job == unsafe { nil }
		&& !jrun_backlog(ms) {
		return store_jrun_seal(mut ms)!
	}
	if store_jrun_seal_due(ms) {
		jrun_seal_bg_begin(mut ms)
	}
	return false
}

// jrun_seal_bg_wait — wait for the store's background seal in flight (none: at
// once); it is not adopted
fn jrun_seal_bg_wait(ms &MemStore) {
	job := jrun_bg_get(ms)
	if job == unsafe { nil } {
		return
	}
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(100 * time.microsecond)
	}
}

// jrun_seal_bg_join — wait for the store's background seal and adopt it, a
// commit of its own (caller holds the op-lock, between flushes). Answers
// whether a background seal was adopted since the last join (by this join, or
// by a flush before it).
fn jrun_seal_bg_join(mut ms MemStore) !bool {
	job := jrun_bg_get(ms)
	if job != unsafe { nil } {
		jrun_seal_bg_wait(ms)
		store_jrun_bg_stage(mut ms)!
		if jrun_bg_get(ms) != unsafe { nil } {
			store_cxpack_flush_at(mut ms)!
			if store_jrun_bg_install(mut ms) && !store_jrun_holding(ms) {
				ms.obj_pack.run_seal_due()
			}
		}
	}
	return jrun_bg_mark_adopted(ms, false)
}

// cx-platform-store#197 P5: the seal under steady appends stays off the appending thread
// (store_jrun_seal_flushed). CX_STORE_197_P5=0: the form before (a job's install on a log due
// to rotate is followed by a seal of the rest on the flush; #212 P1's backlog aside).
const jrun_steady_off = os.getenv('CX_STORE_197_P5') == '0'

__global (
	// tests: 1 on, 0 off, -1 the environment's
	g_jrun_197_p5 = i8(-1)
	// tests: the unsealed run bytes past which the appending thread seals (0: the default)
	g_jrun_steady_max = i64(0)
	// READ: the seals the appending thread made past that bound, and the closes that left a
	// running job's records in the log
	g_jrun_steady_seals = u64(0)
	g_jrun_close_left   = u64(0)
	// READ: the rests under one seal bound the appending thread sealed so a due log rotates,
	// and the largest of them (bytes of run records)
	g_jrun_rest_seals = u64(0)
	g_jrun_rest_max   = i64(0)
	// READ (cx-platform-store#226): the rests the appending thread sealed because the log's file
	// reached its cap (pack_active_file_cap), whatever their size
	g_jrun_cap_seals = u64(0)
	// READ (cx-platform-store#226 S1b): the checkpoints joined at the hard backstop so the log
	// could rotate
	g_jrun_cap_ckpt_joins = u64(0)
	// READ (cx-platform-store#226 S5): the eager jobs over the cap, the largest rest a cap seal
	// sealed, the seals at the hard backstop, and the longest time a log stayed over its cap
	g_jrun_cap_eager_jobs  = u64(0)
	g_jrun_cap_rest_max    = i64(0)
	g_jrun_cap_hard_seals  = u64(0)
	g_jrun_cap_over_ns_max = u64(0)
	g_jrun_cap_over_t0     = u64(0)
	// tests: the close's rest bound (0: jrun_close_rest_cap); READ: the closes that left a rest
	// past it in the log
	g_jrun_close_rest      = i64(0)
	g_jrun_close_rest_left = u64(0)
	// READ: the jobs a journal's open began, and the jobs an op's end adopted
	g_jrun_open_jobs = u64(0)
	g_jrun_op_adopts = u64(0)
	// the jobs in flight in the process (a cheap test before the registry's lock)
	g_jrun_bg_live = u64(0)
)

fn jrun_steady() bool {
	if g_jrun_197_p5 >= 0 {
		return g_jrun_197_p5 == 1
	}
	return !jrun_steady_off
}

// jrun_steady_cap — the unsealed run bytes a log may hold under steady appends before the
// appending thread seals them (store.md, the active log carries the journal's runs): 128 MiB,
// the smallest power of two over the 768,000-record row's 87 MB of runs with room for the
// worker's lag (DESIGN-197 addendum 2, RULING DECIDE-1 09:22 ET 12-17)
pub const jrun_steady_cap = i64(128 * 1024 * 1024)

// jrun_close_rest_cap — the unsealed run bytes the store's last close seals itself (about 35
// ms); a larger rest stays in the log for the next open (DESIGN-197 addendum 2)
pub const jrun_close_rest_cap = i64(4 * 1024 * 1024)

// jrun_steady_max — jrun_steady_cap, or a test's bound; a seal bound raised past half the cap
// (a test's, CX_JRN_RUN_SEAL_BYTES) raises it to two of those bounds
fn jrun_steady_max() i64 {
	if g_jrun_steady_max > 0 {
		return g_jrun_steady_max
	}
	two := 2 * jrun_seal_first()
	return if two > jrun_steady_cap { two } else { jrun_steady_cap }
}

// READ (cx-platform-store#226 S5, design-store226b 13:04 ET 12-20): the phases of a cap
// rotation on the appending thread, ns summed with their counts: [0] the wait for the job in flight
// (its adoption), [1] store_jrun_seal of the rest, [2] store_cxpack_rotate_due, [3] in it
// store_seal_begin, [4] store_seal_join, [5] store_cxpack_persist_log_refs, [6] the first flush
// on the new log, [7] the whole flush that took the cap seal
__global (
	g_226_ph_ns    [8]u64
	g_226_ph_n     [8]u64
	g_226_ph_armed bool
	g_226_ph_next  bool
)

fn jrun_226_ph(i int, t0 u64) u64 {
	t := time.sys_mono_now()
	g_226_ph_ns[i] += t - t0
	g_226_ph_n[i]++
	return t
}

// jrun_226_ph_line — the phases for the row line
pub fn jrun_226_ph_line() string {
	names := ['join', 'seal', 'rotate', 'seal_begin', 'seal_join', 'persist_refs', 'next_flush',
		'flush']
	mut parts := []string{}
	for i in 0 .. 8 {
		parts << '${names[i]} ${f64(g_226_ph_ns[i]) / 1000000.0:.1f} ms/${g_226_ph_n[i]}'
	}
	return parts.join(', ')
}

fn jrun_226_ph_reset() {
	for i in 0 .. 8 {
		g_226_ph_ns[i] = 0
		g_226_ph_n[i] = 0
	}
	g_226_ph_armed = false
	g_226_ph_next = false
}

// jrun_cap_seal_timed — a cap seal, its wait for the job in flight timed apart from the seal
fn jrun_cap_seal_timed(mut ms MemStore) !bool {
	g_226_ph_armed = true
	mut t := time.sys_mono_now()
	jrun_seal_bg_join(mut ms)!
	t = jrun_226_ph(0, t)
	ok := store_jrun_seal(mut ms)!
	jrun_226_ph(1, t)
	return ok
}

// jrun_cap_rest_max — cx-platform-store#226 S5: the largest rest the appending thread seals after
// an install on a log over its cap (about 50 ms); a larger rest goes to the next eager job
const jrun_cap_rest_max = i64(8 * 1024 * 1024)

fn jrun_cap_rest_note(rest i64) {
	if rest > g_jrun_cap_rest_max {
		g_jrun_cap_rest_max = rest
	}
}

// jrun_cap_over_note — READ: the time from the flush that found the log over its cap to the
// first flush that finds it under (the rotation)
fn jrun_cap_over_note(over bool) {
	if over {
		if g_jrun_cap_over_t0 == 0 {
			g_jrun_cap_over_t0 = time.sys_mono_now()
		}
		return
	}
	if g_jrun_cap_over_t0 != 0 {
		d := time.sys_mono_now() - g_jrun_cap_over_t0
		if d > g_jrun_cap_over_ns_max {
			g_jrun_cap_over_ns_max = d
		}
		g_jrun_cap_over_t0 = 0
	}
}

// store_jrun_open_drain — cx-platform-store#197 P5 (design-store216d 09:35 ET 12-17 (i)): a
// journal's open begins a job when the store's log holds unsealed run records (a rest a close
// left, or a log a kill left), so the debt drains from the open on
fn store_jrun_open_drain(store_id int) {
	if !jrun_steady() {
		return
	}
	mut ms := store_lookup(store_id) or { return }
	if ms.obj_pack == unsafe { nil } || !store_jrun_bg_ok(ms) {
		return
	}
	store_lock_enter(mut ms)
	// a debt of one seal bound or more (a let-go job's records, a kill's log): a smaller rest (a
	// close's few hundred records) stays for the flush's due rule or the close, and an open that
	// only reads (a verify) leaves the log as the close left it (journal_zero_ahead_213 case 2)
	if store_jrun_holding(ms) && jrun_bg_get(ms) == unsafe { nil }
		&& ms.obj_pack.run_live_bytes() >= jrun_seal_bytes() {
		if jrun_seal_bg_begin(mut ms) {
			g_jrun_open_jobs++
		}
	}
	store_lock_exit(mut ms)
}

// store_jrun_op_adopt — cx-platform-store#197 P5 (design-store216d 09:35 ET 12-17 (ii)): at the
// end of an op that held the store's op-lock, a finished job is adopted with its own commit and
// the next begins, only where that commit syncs nothing on this thread (the store's durability
// `background` or `none`): elsewhere the next write's flush, or the close, adopts it. An
// adoption that fails leaves the op's answer as it is (the job is dropped or kept).
fn store_jrun_op_adopt(mut ms MemStore) {
	if stdatomic.load_u64(&g_jrun_bg_live) == 0 || !jrun_steady() || ms.obj_pack == unsafe { nil }
		|| ms.closing_ids.len > 0 {
		return
	}
	if ms.durability != .background && ms.durability != .nosync {
		return
	}
	job := jrun_bg_get(ms)
	if job == unsafe { nil } || job.staged || job.staging || stdatomic.load_u64(&job.done) == 0 {
		return
	}
	// (job.staging: an op inside the job's own stage — a seal outside an op puts the seal's blobs,
	// and each put's lock exit is the outermost; an adopt there joins the same job, whose install
	// waits for the directory's write lock this thread's stage holds as a reader)
	// no adopt while a free cold read is registered: the join's flush can retire a cold stack, and
	// the retire waits for every free reader, the one this op holds too (the append's spec head
	// lets the op-lock go holding one; journal_zero_ahead_213 hung in it on box-p), or a reader
	// that needs this op-lock to leave. The next op's end or the close adopts the job.
	if stdatomic.load_u64(&g_cold_free_readers) > 0 {
		return
	}
	// nor while the active log's zeroing is taken and not yet written: the adopt appends the
	// seal's blobs, an append waits for that zeroing, and the flusher that took it runs it only
	// after this exit (store_bg_flush_once; the drain row hung in it on box-p)
	if ms.obj_pack.zero_ahead_pending() {
		return
	}
	jrun_seal_bg_join(mut ms) or { return }
	g_jrun_op_adopts++
	// the next job begins only at the rest threshold (jrun_rest_bound: one seal bound, at least
	// 1 MiB): a job begun at once on the few records appended while the last one ran seals tens
	// of KB, and many small run objects take more bytes than one (journal_zero_ahead_213 read
	// 77.2 B a record with 56 such jobs, 59.8 without; pv125-p4h 19:59 ET 12-17). A smaller rest
	// waits for the flush's own due rule or the close.
	// Why run_log_bytes here and run_live_bytes in store_jrun_open_drain: the two differ only by
	// the records an open found already sealed (runs_dead_at), which this process's adoptions
	// drop with their prefix (runs_sealed_prefix). At an open those records are all there is to
	// tell apart, so the drain walks the log (run_live_bytes); here, after an adoption, the
	// counter (run_log_bytes, O(1)) reads the same bytes, or more by an open's sealed record past
	// the prefix (never fewer), without a walk of up to 8 MiB of records at each adoption.
	if store_jrun_holding(ms) && jrun_bg_get(ms) == unsafe { nil }
		&& ms.obj_pack.run_log_bytes() >= jrun_rest_bound() {
		jrun_seal_bg_begin(mut ms)
	}
}

// jrun_rest_bound — the rest a job left that seals on the appending thread so a due log rotates:
// one seal bound, and at least the store's own (1 MiB), so a test's small bound does not read a
// worker that outlives a few pages as one that is behind
fn jrun_rest_bound() i64 {
	b := jrun_seal_bytes()
	return if b > jrun_seal_bytes_default { b } else { jrun_seal_bytes_default }
}

fn jrun_close_rest() i64 {
	return if g_jrun_close_rest > 0 { g_jrun_close_rest } else { jrun_close_rest_cap }
}

// store_jrun_close_seal_due — at the store's last close (no running job left), whether the close
// seals the log's runs and rotates it: as store_jrun_dead_due says, and with P5 on only when the
// unsealed rest is jrun_close_rest() or less (a larger rest stays in the log)
fn store_jrun_close_seal_due(ms &MemStore) bool {
	// cx-platform-store#226 (DESIGN-226 point 3): a closed store never leaves a log over its cap,
	// whatever its rest (at most one seal of jrun_steady_max() bytes, paid once by a bulk append)
	if ms.obj_pack != unsafe { nil } && !ms.read_only && ms.root != '' && ms.obj_pack.runs_ok()
		&& ms.obj_pack.log_file_over() {
		return true
	}
	if !store_jrun_dead_due(ms) {
		return false
	}
	if !jrun_steady() {
		return true
	}
	if ms.obj_pack.run_live_bytes() <= jrun_close_rest() {
		return true
	}
	g_jrun_close_rest_left++
	return false
}

// store_jrun_close_job — cx-platform-store#197 P5, at the store's last close: a finished
// background seal is adopted (a commit of its own); a running one is let go, not waited for:
// its records stay in the log, which the reopen reads (as after a kill). Answers whether a
// running job was let go (the close then seals nothing, as its records lead the log).
fn store_jrun_close_job(mut ms MemStore) !bool {
	if !jrun_steady() {
		return false
	}
	job := jrun_bg_get(ms)
	if job == unsafe { nil } {
		return false
	}
	// cx-platform-store#226: a log over its cap is not left to the reopen: the running job is
	// waited for, and the close seals the rest (store_jrun_close_seal_due)
	if stdatomic.load_u64(&job.done) != 0
		|| (ms.obj_pack != unsafe { nil } && ms.obj_pack.log_file_over()) {
		jrun_seal_bg_join(mut ms)!
		return false
	}
	jrun_bg_set(ms, unsafe { nil })
	g_jrun_close_left++
	return true
}
