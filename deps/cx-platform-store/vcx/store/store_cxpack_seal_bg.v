module store

import os
import time
import cxstore
import sync.stdatomic

// store_cxpack_seal_bg.v — the active log seals OFF the group-commit leader's
// commit (cx-private#784 lever (2); store.md §10.1, "The active log seals off
// the commit path"; the backend half is cxstore/objectstore_pack_seal.v).
//
// The leader only ROTATES (lock held): the full log is renamed aside and a
// fresh one takes the next commits. A worker then writes the sealed segment
// and appends the log's refs records the manifest lacks,
// with their `W <gen> <n>` line, to the manifest — flushed `full`. The next
// flush adopts it under the lock: the segment is renamed into place and the
// sealing log removed.
//
// While a seal is in flight no checkpoint starts (its manifest rewrite and
// the worker's manifest append would race) and no second seal starts (a log
// that fills again first waits for this one). Close, compaction, a
// checkpoint, an explicit seal, key rotation and shred join it first.
//
// cx-private#2037 P28X (CX_2037_SEALNOW=1, default off): a log that comes due
// while a checkpoint JOB is in flight rotates at its threshold instead of
// filling on until the job's adoption (it sealed at up to ~2x the threshold:
// W2's max RSS spikes). Its job is HELD: the worker flushes the closed log
// and writes the segment's temp file, and stops; the sidecar and manifest
// appends (which the job's renames would lose) wait for the job's adoption,
// which marks the prefix of the sealing log's records its images hold
// (store_ckpt_mark_sealing, store_lineage_log_marked). The next poll after
// the adoption re-queues the job with the records still lacking
// (store_seal_release); a join adopts the checkpoint first. A kill before
// the adoption reopens through the old manifest and the sealing log; a kill
// after it through the new manifest's W line for the sealing log's
// generation — the seal an open finishes (store_seal_finish_open).

@[heap]
struct SealJob {
	mp   string
	side string // the lineage sidecar the sealing log's acts reach ('' none; cx-platform-store#25)
	// cx-platform-store#60: how long each of the job's `full` flushes waits for
	// the store's flusher to make the device flush (store_job_defer_ms; 0: none)
	defer_ms int
	// cx-platform-store#151 P1: the level the job flushes at (store_take_job_level)
	level cxstore.Durability
mut:
	spec  cxstore.SealSpec
	// P28X: rotated beside a checkpoint job in flight — the sidecar and
	// manifest stages wait for its adoption (store_seal_release)
	hold  bool
	done  u64
	err   string
	us    i64
	// the stages done: a retry after a failure redoes only the rest, so the
	// manifest never receives the log's records twice
	log_done   bool // the closed log's flush (cx-platform-store#60): tests read it
	seg_done   bool
	lin_done   bool
	man_done   bool
	spare_done bool // the next rotation's spare log was tried (cx-platform-store#60)
	spare_ok   bool // and is made
}

// store_seal_bg_ok — this flush may seal its log in the background (the
// checkpoint's own condition: the group-commit leader of a local cxpack store).
fn store_seal_bg_ok(ms &MemStore) bool {
	return ms.bg_ckpt && ms.obj_pack != unsafe { nil } && ms.obj_pack.active_on()
		&& !ms.read_only && ms.root != '' && os.getenv('CX_STORE_SEAL_SYNC') == ''
}

// store_seal_begin rotates the full log and starts the worker (caller holds
// the op-lock; no checkpoint is in flight).
fn store_seal_begin(mut ms MemStore, mp string) ! {
	store_seal_join(mut ms)!
	spec := ms.obj_pack.seal_rotate() or {
		return error('cxpack ${ms.root}: log rotation failed: ${err.msg()}')
	}
	store_seal_count(spec.idx.len())
	mut job := &SealJob{
		spec: spec
		mp:   mp
		side: if store_lineage_local_active(ms) { ms.lineage_path } else { '' }
		defer_ms: store_job_defer_ms(ms)
		level:    store_take_job_level(mut ms, store_job_kind_seal)
		hold: ms.ckpt_job != unsafe { nil }
	}
	if fab_trace_on() {
		eprintln('[fab-trace side=store step=cxpack-seal-begin objs=${spec.idx.len()} held=${job.hold}]')
	}
	ms.seal_job = job
	// registered before the spawn: a close -> reopen of this root waits for it
	fold_reg_enter(ms.root)
	spawn store_seal_run(mut job, ms.root)
}

fn store_seal_run(mut job SealJob, root string) {
	t0 := time.sys_mono_now()
	cxstore.sync_defer_begin(job.defer_ms)
	cxstore.sync_level_begin(job.level)
	store_seal_work(mut job) or { job.err = err.msg() }
	cxstore.sync_level_end()
	cxstore.sync_defer_end()
	job.us = (time.sys_mono_now() - t0) / 1000
	fold_reg_exit(root)
	stdatomic.store_u64(&job.done, 1)
}

// store_seal_work — the worker's I/O (no lock, no MemStore): the segment's
// temp file, then the refs records and their W line on the manifest. The
// order is the synchronous seal's: the refs reach the manifest only once the
// objects they name are in a durable segment (or still in the sealing log,
// which outlives both until the adoption).
fn store_seal_work(mut job SealJob) ! {
	// cx-platform-store#60: at `background` the rotation left the closed
	// log's device flush to this job (no flush on the writers' op-lock): it
	// comes first, so the acknowledged bytes reach the device before the
	// segment's writes queue behind them
	if !job.log_done {
		cxstore.seal_log_flush(job.spec)!
		job.log_done = true
	}
	if !job.seg_done {
		cxstore.seal_write(job.spec)!
		job.seg_done = true
	}
	if job.hold {
		return // P28X: the rest waits for the checkpoint's adoption
	}
	if !job.lin_done {
		store_seal_lineage_append(job.spec, job.side)
		job.lin_done = true
	}
	if !job.man_done {
		store_seal_manifest_append(job.spec, job.mp)!
		job.man_done = true
	}
	// the next rotation's log, its header flushed `full` here instead of on
	// the rotating writer's turn; best-effort: without it the rotation makes
	// its fresh log itself, as before
	if !job.spare_done {
		job.spare_done = true
		job.spare_ok = job.spec.spare != ''
		cxstore.seal_spare_create(job.spec) or { job.spare_ok = false }
	}
}

// store_seal_lineage_append — cx-platform-store#25 (store.md §10.1, "The
// active log carries the lineage acts"): the sealing log's lineage records the
// sidecar lacks, then the `W` record for that log, appended and synced with a
// plain fsync (the job's last file, the manifest, is flushed `full` after it).
// A seal an open finishes appends nothing when the sidecar already ends with
// that `W` record (the kill came after this step). Best-effort like every
// sidecar append: a failure is the gap the next boot's density check catches.
fn store_seal_lineage_append(spec cxstore.SealSpec, side string) {
	if spec.lin == '' || side == '' || !os.exists(side) {
		return
	}
	mark := store_lineage_wal_mark(spec.gen, spec.lin_n)
	if store_lineage_ends_with(side, mark) {
		return
	}
	mut h := cxstore.HeldAppend{}
	defer {
		h.close()
	}
	if h.append_string(side, spec.lin + mark, false) or { false } {
		cxstore.image_sync(h.fd_now())
	}
}

// store_lineage_side_mark — the count the sidecar's last `W` record for the
// log `gen` names (0: none): its first n lineage records are in the sidecar.
fn store_lineage_side_mark(side string, gen u64) int {
	if side == '' || gen == 0 || !os.exists(side) {
		return 0
	}
	data := os.read_file(side) or { return 0 }
	pat := '\nW\t${gen:016x}\t'
	at := data.last_index(pat) or { return 0 }
	rest := data[at + pat.len..]
	end := rest.index('\n') or { return 0 }
	return rest[..end].int()
}

// store_lineage_ends_with — the file's last bytes are `\n` + `rec`.
fn store_lineage_ends_with(path string, rec string) bool {
	size := os.file_size(path)
	want := u64(rec.len + 1)
	if size < want {
		return false
	}
	mut f := os.open(path) or { return false }
	defer {
		f.close()
	}
	mut buf := []u8{len: int(want)}
	n := f.read_bytes_into(size - want, mut buf) or { return false }
	return n == buf.len && buf[0] == `\n` && buf[1..].bytestr() == rec
}

// store_seal_manifest_append appends the sealing log's refs records the
// manifest lacks and their W line, flushed `full`, through a descriptor of
// its own (an os.open_append File carries no fd: an fsync on it syncs fd 0).
fn store_seal_manifest_append(spec cxstore.SealSpec, mp string) ! {
	payload := spec.refs + cxpack_wal_mark(spec.gen, spec.n)
	mut h := cxstore.HeldAppend{}
	defer {
		h.close()
	}
	if !(h.append_string(mp, payload, true) or {
		return error('cxpack manifest ${mp}: ${err.msg()}')
	}) {
		return error('cxpack manifest ${mp} is missing')
	}
}

// store_seal_poll — adopt a finished seal (caller holds the op-lock). A held
// one (P28X) waits for the checkpoint job's adoption, then is re-queued.
fn store_seal_poll(mut ms MemStore) ! {
	if ms.seal_job != unsafe { nil } && stdatomic.load_u64(&ms.seal_job.done) != 0 {
		if ms.seal_job.hold {
			if ms.ckpt_job == unsafe { nil } {
				store_seal_release(mut ms)
			}
			return
		}
		store_seal_adopt(mut ms)!
	}
}

// store_sealnow_on — CX_2037_SEALNOW=1: a due log rotates beside a checkpoint
// job in flight (cx-private#2037 P28X)
fn store_sealnow_on() bool {
	return os.getenv('CX_2037_SEALNOW') == '1'
}

// store_seal_release — P28X: a held seal's job (its first stages done) after
// the checkpoint job's adoption: its records past the ones the adoption
// marked persisted, the rest of its stages in a worker again (caller holds
// the op-lock).
fn store_seal_release(mut ms MemStore) {
	mut job := ms.seal_job
	job.spec = ms.obj_pack.seal_spec_requeued(job.spec)
	job.hold = false
	stdatomic.store_u64(&job.done, 0)
	fold_reg_enter(ms.root)
	spawn store_seal_run(mut job, ms.root)
}

// store_seal_join — wait for the seal in flight and adopt it (caller holds
// the op-lock; the worker never takes it).
fn store_seal_join(mut ms MemStore) ! {
	if ms.seal_job == unsafe { nil } {
		return
	}
	// the op-lock is held: the job flushes for itself now (cx-platform-store#60)
	cxstore.sync_hurry_enter()
	for stdatomic.load_u64(&ms.seal_job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	cxstore.sync_hurry_exit()
	if ms.seal_job.hold {
		// P28X: the checkpoint job is adopted first, then the stages it held
		// run here (a failure is the adopt's retry, as a worker's)
		store_ckpt_join(mut ms)
		mut job := ms.seal_job
		job.spec = ms.obj_pack.seal_spec_requeued(job.spec)
		job.hold = false
		store_seal_work(mut job) or { job.err = err.msg() }
	}
	store_seal_adopt(mut ms)!
}

fn store_seal_adopt(mut ms MemStore) ! {
	job := ms.seal_job
	ms.seal_job = unsafe { nil }
	if job.err != '' {
		// the worker failed (a full disk, an I/O error): the sealing log still
		// holds everything; finish the stages left here, synchronously, or
		// raise (and keep the job, to retry them at the next flush)
		mut j := job
		store_seal_work(mut j) or {
			ms.seal_job = job
			return error('cxpack ${ms.root}: log seal failed: ${err.msg()}')
		}
	}
	if fab_trace_on() {
		eprintln('[fab-trace side=store step=cxpack-seal-adopt objs=${job.spec.idx.len()} work-us=${job.us}]')
	}
	ms.obj_pack.seal_adopt(job.spec) or {
		return error('cxpack ${ms.root}: sealed segment install failed: ${err.msg()}')
	}
	if job.spare_ok {
		ms.obj_pack.spare_ready(job.spec)
	}
}

// store_seal_finish_open — an open found a seal a kill cut short (a sealing
// log beside the active one): finish it now, before the store takes writes.
fn store_seal_finish_open(mut ms MemStore, mp string) ! {
	if ms.obj_pack == unsafe { nil } || !ms.obj_pack.sealing_on() || ms.read_only {
		return
	}
	side := store_lineage_path_of(ms) // the lineage opens after this (store_register)
	// cx-private#2037 P28X: the sidecar may hold a prefix of the sealing log's
	// lineage records already — a checkpoint's sidecar (its `W` record for
	// this generation) — as the manifest's `W` line holds a prefix of its refs
	// records (the replay marked those): only the records past it are appended,
	// else the sidecar holds acts twice and the next open reseeds the lineage
	k := store_lineage_side_mark(side, ms.obj_pack.sealing_gen())
	if k > 0 {
		ms.obj_pack.sealing_lin_persisted_upto(k)
	}
	spec := ms.obj_pack.seal_spec()
	mut job := &SealJob{
		spec: spec
		mp:   mp
		side: side
	}
	store_seal_work(mut job) or {
		return error('cxpack ${ms.root}: finishing an interrupted log seal failed: ${err.msg()}')
	}
	ms.obj_pack.seal_adopt(spec) or {
		return error('cxpack ${ms.root}: finishing an interrupted log seal failed: ${err.msg()}')
	}
}

// store_seal_clear_for_checkpoint — a due checkpoint may start: no seal is in
// flight. One in flight defers the checkpoint to a later flush until the refs
// delta reaches twice the floor; past that it is waited out, so a store whose
// log seals back to back never starves its checkpoints.
fn store_seal_clear_for_checkpoint(mut ms MemStore) !bool {
	if ms.seal_job == unsafe { nil } {
		return true
	}
	store_seal_poll(mut ms)!
	if ms.seal_job == unsafe { nil } {
		return true
	}
	floor := store_refs_floor(ms)
	if ms.refs_delta <= 2 * floor {
		return false
	}
	store_seal_join(mut ms)!
	return true
}
