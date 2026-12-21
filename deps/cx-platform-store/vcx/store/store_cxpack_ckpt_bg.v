@[has_globals]
module store

import os
import time
import cxstore
import sync.stdatomic

// store_cxpack_ckpt_bg.v — the refs checkpoint and the lineage seal OFF the
// group-commit leader's op-lock (cx-private#784 S2b).
//
// The refs checkpoint fires every cxpack_checkpoint_floor manifest records,
// and with the lineage seal that rides it, it ran inline on the group-commit
// leader while the leader held the op-lock: encode the levels (or the whole
// base past the quarter rule), merge, write and F_FULLFSYNC four to six
// images and two rewritten files. In a `sample` of a journal writer that was
// ~40 % of the append thread (W=1, durability none), and at W=64 every writer
// of the batch, and every writer arriving behind the lock, waited out the
// ~80 ms it took: the p99 tail of the #784 W1 rows.
//
// Now the leader does only the in-memory half under the lock — the FREEZE:
//   1. the hot refs tier is encoded as one level image (the cheap part:
//      O(the delta), no stack walk) and adopted at once as the stack's new
//      top, held in memory (cold_refs_mem); the hot maps restart empty, as
//      after any checkpoint;
//   2. the lineage tail since the last seal is encoded as one segment and
//      adopted the same way (lin_cold_mem); the staged acts are drained to
//      the current sidecar first, so it stays whole.
// Readers see exactly the state a synchronous checkpoint would leave: the
// stack's content is the same, only its top image is not on disk yet.
//
// A background worker (store_ckpt_run) then does the rest without any lock,
// reading only the immutable images: it writes every in-memory image to its
// file, runs the level merges or the full rebase into a new base, and writes
// the new manifest header and the new lineage sidecar head as TEMP files.
// Each file is synced plain but the last, which is flushed `full` and drains
// them all (ckpt_write). It renames nothing and touches no MemStore field.
//
// The next flush on the leader (or a join: close, seal, compaction, a full
// checkpoint) ADOPTS the result under the lock: rename the manifest temp over
// the manifest, mark the log's refs records the image holds as persisted,
// swap the stack for the mapped final one (same content, so the hot tier —
// everything written since the freeze, relative to that content — stands as
// it is), then append the acts recorded since the freeze to the sidecar temp
// and rename it over the sidecar. Renames happen only here, under the lock,
// in the synchronous checkpoint's order (manifest, then sidecar).
//
// Crash order: until the adoption the old manifest, its images, the active
// log (whose refs records stay unpersisted, and which does not seal while a
// job is in flight) and the old sidecar (which kept every act) recover the
// whole state, exactly as before the checkpoint started. The images a worker
// wrote and no manifest names are swept by the next checkpoint. The sidecar
// rename after the manifest's is the synchronous order: a kill between them
// boots through the lineage's slow path, as it always did.
//
// A failed worker leaves the in-memory stack as it is (its top level only in
// memory); the next checkpoint writes every in-memory image again. Only the
// group-commit leader starts a job (ms.bg_ckpt); every other flush — a direct
// store_cxpack_flush, a store without the active log, the first checkpoint —
// checkpoints synchronously as before. CX_STORE_CKPT_SYNC=1 forces that for
// every flush (A/B rows).

@[heap]
struct CkptJob {
	root     string
	lin_path string
	// the refs stack as adopted at the freeze (shared with the store, never
	// closed by the worker) and what the job does with it
	levels []&ColdRefs
	names  []string
	sums   []string
	full   bool
	cap    int
	erased [][]string
	gen0   int // the first refs generation reserved for this job
	wgen   u64
	wn     int
	mark   bool
	// the lineage, when this store keeps a local sidecar
	lin      bool
	segs     []&LinCold
	lnames   []string
	lsums    []string
	lgen0    int
	lin_head string // header, epoch and floor records, as of the freeze
	// P26X (2) (CX_2037_LEADIO=1): the freeze handed the tail over raw; the
	// job writes the header records from the epoch and floors as of the
	// freeze (lh_feed, lh_floors) and the frozen heads
	lh_job    bool
	lh_feed   string
	lh_floors map[string]i64
	// cx-platform-store#25: the acts ride the active log (store_lineage_rides_log);
	// lin_mark is the `W` record for the log's lineage records the frozen tail
	// holds (lmark_gen, lmark_n)
	rides     bool
	lin_mark  string
	lmark_gen u64
	lmark_n   int
	tr       bool
	// cx-platform-store#60: how long the job's `full` flush waits for the
	// store's flusher to make the device flush (store_job_defer_ms; 0: none)
	defer_ms int
	// cx-platform-store#151 P1: the level the job flushes at (store_take_job_level)
	level cxstore.Durability
	// cx-private#2037 P24X (CX_2037_LEADIO=1, read at the freeze): the job
	// renames the manifest (and a log-riding lineage sidecar) and builds the
	// new stacks itself; the adopt under the store lock is the swap alone, its
	// closes and sweeps run after the lock is let go
	ul bool
	// P26X (store_sfilt_prep_2037.v): the job prepares the filter part of its
	// newly capped levels / segments off the lock — the filters the freeze
	// adopted (nil: none), their tables' next slot index (-1: no table)
	sfp_on  bool
	// M3 (CX_2037_SFPREPJOB=1 with CX_2037_SFSMALL=1): the job hashes the
	// newly capped levels' keys off the lock; the adopt's cover places them
	sfs_hs  bool
	rsf     voidptr
	rbase   int
	lsf     voidptr
	lbase   int
	keep_hs bool
mut:
	nst          &ColdStack = unsafe { nil }
	lprep        &SfPrep    = unsafe { nil } // P26X: the lineage filter part
	nl           &LinStack  = unsafe { nil }
	renamed      bool
	side_renamed bool
	done       u64
	err        string
	out        []&ColdRefs
	out_names  []string
	out_sums   []string
	man_tmp    string
	lout       []&LinCold
	lout_names []string
	lout_sums  []string
	side_tmp   string
	opened     []&ColdRefs // every refs image the worker mapped
	lopened    []&LinCold  // every lineage image the worker mapped
	fresh      []string    // every refs image path the worker wrote
	n_image    int         // the job's files synced plain (image_sync)
	n_full     int         // ... and flushed `full`: one, the last
	// cx-private#2037 P33X: the device of the job's last file and the `full`
	// device flushes begun on it before that file's flush (its write is older)
	cov_dev u64
	cov_b0  u64
	named   bool
	lfresh     []string    // every lineage image path the worker wrote
	us_work    i64
	ck         CkMeter // P23X: the job's allocation census (store_cklean_2037.v)
}

// a job names at most this many new images per kind (one per in-memory
// level, then one per merge or the one base: O(log) of the store's life)
const ckpt_gen_reserve = 64

fn ckpt_sum(img []u8) string {
	return '${u32(cold_u32(img, img.len - 4)):08x}'
}

// READ (cx-platform-store#222 F1): the refs checkpoints a flush took on its own thread (the
// synchronous form, store_cxpack_checkpoint_mode) and the ones it began as a job
__global (
	g_222_ckpt_inline = u64(0)
	g_222_ckpt_jobs   = u64(0)
)

// store_ckpt_bg_ok — this flush may take its checkpoint in the background.
fn store_ckpt_bg_ok(ms &MemStore) bool {
	return (ms.bg_ckpt || store_222_ckpt_quiet(ms)) && store_ckpt_bg_can(ms)
}

// store_ckpt_bg_leader_ok — a group-commit leader's (or a scope's) checkpoint runs in the
// background, so its redundant refs records are a checkpoint's to clear, not a compaction's
// (store.md §10.1, cx-platform-store#18). cx-platform-store#222 F1 re-cut (design-store222f):
// F1 moves where a background store's checkpoint runs, not whether its flush compacts — read
// with store_ckpt_bg_ok there, a `none`/`background` store's redundant manifest took the
// checkpoint branch and was never compacted (store_compact_blob_heap_200: ms.compactions 0).
fn store_ckpt_bg_leader_ok(ms &MemStore) bool {
	return ms.bg_ckpt && store_ckpt_bg_can(ms)
}

fn store_ckpt_bg_can(ms &MemStore) bool {
	return ms.obj_pack != unsafe { nil } && ms.obj_pack.active_on() && !ms.read_only
		&& ms.root != '' && os.getenv('CX_STORE_CKPT_SYNC') == ''
}

// cx-platform-store#222 F1 (design-store222c): on a store at `background` (or `none`) every
// flush takes a due refs checkpoint in the background, as a group-commit leader's and a scope's
// commit do (#784 S2b, #17). Taken in the flush, the checkpoint wrote the manifest header with a
// full device flush (F_FULLFSYNC) inside the op-lock hold: the #197 P5 op-end adopt's flush, run
// from an op's lock exit, held the lock 11.8-15.8 ms in 14 of 48 emit-row runs, and was 5 of the
// 7 commits over 8.6 ms (box-p ds222b/r2, the hold watchdog's stacks: store_lock_exit ->
// store_jrun_op_adopt -> jrun_seal_bg_join -> store_cxpack_flush ->
// store_cxpack_checkpoint_mode -> store_write_file_sync). At these levels no commit's receipt
// waits for a device flush, so none waits for the checkpoint's: its job writes the images and
// flushes them off the lock. CX_STORE_222_F1=0 keeps the checkpoint in the flush (A/B reads).
__global g_222_f1 = i8(-1) // tests: 1 on, 0 off, -1 the environment's

fn store_222_ckpt_quiet(ms &MemStore) bool {
	if ms.durability != .background && ms.durability != .nosync {
		return false
	}
	if g_222_f1 < 0 {
		g_222_f1 = if os.getenv('CX_STORE_222_F1') == '0' { i8(0) } else { i8(1) }
	}
	return g_222_f1 == 1
}

fn store_lineage_local_active(ms &MemStore) bool {
	return ms.lineage_active && ms.lineage_path != '' && !ms.read_only
		&& !store_lineage_is_bucket(ms)
}

// store_ckpt_begin — the FREEZE (caller holds the op-lock): adopt the hot
// tier and the lineage tail as in-memory images, then start the worker.
fn store_ckpt_begin(mut ms MemStore) ! {
	// cx-private#2037 P24X: the frozen state names only objects in the log
	if ms.obj_pack != unsafe { nil } {
		ms.obj_pack.leadio_settle()!
	}
	// P24X freeze READ: the freeze's time by step (us, on the ckpt-freeze trace line)
	tf0 := time.sys_mono_now()
	mut fu := [16]u64{}
	mut tf := tf0
	for k in 0 .. 16 {
		g_sfa[k] = 0
	}
	s2_store_census(ms, 'freeze')
	tf = adopt_step(mut fu, 0, tf)
	mut ck := ck_meter()
	live := store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	hot := ms.obj_roots.len + ms.aliases.len + ms.cold_dead.len + ms.cold_alias_dead.len
	cap := store_cold_cap(ms)
	// a store's first checkpoint (no images yet) is a full one: its base
	full := store_refs_rebase_due(ms, live, hot, cap)
	tf = adopt_step(mut fu, 1, tf)
	// P26X (2b): with CX_2037_LEADIO on and CX_2037_REFSRAW=1 (off since the
	// landing defaults: the landing env ran REFSRAW=0) the hot refs are handed to the job raw
	rraw := os.getenv('CX_2037_LEADIO') != '0' && os.getenv('CX_2037_REFSRAW') == '1'
	mut img := []u8{}
	mut lvl := &ColdRefs(unsafe { nil })
	name := cxpack_refs_prefix + '${ms.refs_gen + 1:08}'
	if rraw {
		mut rerased := [][]string{cap: ms.erased_order.len}
		for h in ms.erased_order {
			t := ms.erased[h] or { continue }
			rerased << [h, t]
		}
		lvl = cold_refs_raw(mut ms, rerased)
		tf = adopt_step(mut fu, 2, tf)
	} else {
		img = if cklean_on() { store_ck_encode_level(mut ms) } else { store_cxpack_refs_encode_level(ms) }
		stdatomic.add_u64(&g_freeze_encodes, 1)
		tf = adopt_step(mut fu, 2, tf)
		lvl = cold_refs_mem(img, name)!
	}
	tf = adopt_step(mut fu, 3, tf)
	ck.to(ck_freeze_level)
	lin := store_lineage_local_active(ms)
	// P26X (2): with CX_2037_LEADIO on and CX_2037_LINRAW=1 (off since the
	// landing defaults) the lineage tail is handed to the job
	// raw (moved, not encoded) and the job writes the header records
	lraw := lin && os.getenv('CX_2037_LEADIO') != '0' && os.getenv('CX_2037_LINRAW') == '1'
	mut lh_floors := map[string]i64{}
	mut segs := []&LinCold{}
	mut lnames := []string{}
	mut lsums := []string{}
	mut lin_head := ''
	if lin {
		if ms.lin_cold != unsafe { nil } {
			segs = ms.lin_cold.segs.clone()
			lnames = ms.lin_cold.names.clone()
			lsums = ms.lin_cold.sums.clone()
		}
		tail := ms.advances
		if lraw && (tail.len > 0 || segs.len == 0) {
			lname := lin_cold_prefix + '${ms.lin_gen + 1:08}'
			mut rs := lin_cold_raw(tail, mut ms.adv_pos)
			mut rr := rs.raw
			rr.sc = ms.ck_lin
			ms.ck_lin = LinEncScratch{}
			segs << rs
			lnames << lname
			lsums << '' // the job's encode names it
		} else if tail.len > 0 || segs.len == 0 {
			limg := if cklean_on() {
				store_ck_lin_encode(mut ms, tail)
			} else {
				lin_encode(LinActs{ tail: tail }, ms.adv_pos)
			}
			stdatomic.add_u64(&g_freeze_encodes, 1)
			stdatomic.add_u64(&g_freeze_lin_encodes, 1)
			lname := lin_cold_prefix + '${ms.lin_gen + 1:08}'
			seg := lin_cold_mem(limg, lname) or {
				mut l := lvl
				l.close()
				return err
			}
			segs << seg
			lnames << lname
			lsums << ckpt_sum(limg)
		}
		if lraw {
			lh_floors = ms.adv_floor.clone()
		} else if cklean_on() {
			lin_head = store_ck_lin_head(ms)
		} else {
			mut sb := []string{}
			sb << '${store_lineage_header}\n'
			sb << store_lineage_epoch_record(ms.feed_boot)
			mut fkeys := ms.adv_floor.keys()
			fkeys.sort()
			for k in fkeys {
				fl := ms.adv_floor[k] or { continue }
				sb << store_lineage_floor_record(k, fl, store_adv_head(ms, k))
			}
			lin_head = sb.join('')
		}
	}
	ck.to(ck_freeze_lineage)
	// nothing below fails: adopt both halves
	tf = adopt_step(mut fu, 4, tf)
	ms.refs_gen++
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	if ms.cold != unsafe { nil } {
		levels = ms.cold.levels.clone()
		names = ms.cold.names.clone()
		sums = ms.cold.sums.clone()
	}
	levels << lvl
	names << name
	sums << if rraw { '' } else { ckpt_sum(img) } // a raw level: the job's encode names it
	mut erased := [][]string{cap: ms.erased_order.len}
	for h in ms.erased_order {
		t := ms.erased[h] or { continue }
		erased << [h, t]
	}
	wgen, wn := store_active_refs_gen_n(ms)
	gen0 := ms.refs_gen + 1
	ms.refs_gen += ckpt_gen_reserve
	st := cold_stack_of(levels, names, sums)
	tf = adopt_step(mut fu, 5, tf)
	// cx-platform-store#73: a first checkpoint's manifest gets its header
	// only at the adoption; until then the flushes write A/X records
	ms.cold_unheaded = ms.cold_unheaded || ms.cold == unsafe { nil }
	// the stack holds the store's documents in their order: what a visit kept stands
	// (cx-platform-store#109 slice K)
	stand := store_col_stand_hold(mut ms)
	tf = adopt_step(mut fu, 6, tf)
	if rraw {
		store_refs_raw_take(mut ms, lvl) // P26X (2c): moved, not walked
	}
	store_refs_adopt_cold(mut ms, st)
	tf = adopt_step(mut fu, 7, tf)
	ul := os.getenv('CX_2037_LEADIO') != '0'
	sfp_on := ul && sfp_switch() && !sfp_off() && os.getenv('CX_2037_SFSMALL') == '0'
	sfs_hs := ul && sfp_switch() && !sfp_off() && os.getenv('CX_2037_SFSMALL') != '0'
		&& os.getenv('CX_2037_SFPREPJOB') != '0'
	rsf, rbase := sfprep_at(st.sfilt)
	store_col_stand_restamp(mut ms, stand)
	store_graph_seed_watermarks(mut ms)
	tf = adopt_step(mut fu, 8, tf)
	ms.refs_delta = 0
	// the frozen stack holds every refs record so far: the records an open
	// replays restart from it, as after a compaction (store.md §10.1)
	ms.log_records = live
	ms.refs_crc = st.top_sum()
	mut lgen0 := 0
	mut lsf := voidptr(0)
	mut lbase := -1
	rides := lin && store_lineage_rides_log(ms)
	mut lin_mark := ''
	mut lmark_gen := u64(0)
	mut lmark_n := 0
	if lin {
		if rides {
			// cx-platform-store#25: the staged acts are in the frozen tail; the
			// active log's lineage records so far are too, and the new
			// sidecar's `W` record says so — the log's later records follow it
			ms.lineage_pend = []
			lin_mark, lmark_gen, lmark_n = store_lineage_log_mark(ms)
		} else {
			// the staged acts belong to the frozen tail: they reach the current
			// sidecar now, so it stays whole until the adoption replaces it
			store_lineage_drain(mut ms)
		}
		// the tail's segment took lin_gen + 1 (whether or not one was cut)
		tf = adopt_step(mut fu, 9, tf)
		lgen0 = ms.lin_gen + 2
		ms.lin_gen += 1 + ckpt_gen_reserve
		nl := lin_stack_of(segs, lnames, lsums)
		tf = adopt_step(mut fu, 10, tf)
		fk0 := g_adopt_khash
		store_sfilt_adopt_lin(mut ms, nl)
		g_freeze_khash += g_adopt_khash - fk0
		lsf, lbase = sfprep_at(nl.sfilt)
		ms.lin_cold = nl
		ms.advances = []
		ms.adv_pos = map[string]i64{}
		tf = adopt_step(mut fu, 11, tf)
	}
	mut job := &CkptJob{
		root:     ms.root
		lin_path: ms.lineage_path
		levels:   levels
		names:    names
		sums:     sums
		full:     full
		cap:      cap
		erased:   erased
		gen0:     gen0
		wgen:     wgen
		wn:       wn
		mark:     wn > 0
		lin:      lin
		segs:     segs
		lnames:   lnames
		lsums:    lsums
		lgen0:    lgen0
		lin_head: lin_head
		lh_job:    lraw
		lh_feed:   ms.feed_boot
		lh_floors: lh_floors.move()
		rides:     rides
		lin_mark:  lin_mark
		lmark_gen: lmark_gen
		lmark_n:   lmark_n
		tr:       fab_trace_on()
		defer_ms: store_ckpt_defer_ms(ms)
		level:    store_take_job_level(mut ms, store_job_kind_ckpt)
		ul:       ul
		sfp_on:   sfp_on
		sfs_hs:   sfs_hs
		rsf:      rsf
		rbase:    rbase
		lsf:      lsf
		lbase:    lbase
		keep_hs:  g_sfopen.on
	}
	ck.to(ck_freeze_adopt)
	job.ck = ck
	ms.ckpt_job = job
	// registered before the spawn: a close -> reopen of this root waits for it
	fold_reg_enter(ms.root)
	spawn store_ckpt_run(mut job)
	adopt_step(mut fu, 12, tf)
	store_fold_quiet_mark(mut ms)
	// P26X (2) red counter: the encodes the freeze made under the store lock
	// (the hot refs level, the lineage tail + its floor records)
	stdatomic.add_u64(&g_freeze_n, 1)
	stdatomic.add_u64(&g_freeze_enc_us, int(fu[2] + fu[4]))
	if job.tr {
		eprintln('[fab-trace side=store step=ckpt-freeze full=${full} levels=${levels.len} lin=${lin} freeze-us=${(time.sys_mono_now() - tf0) / 1000} f-census=${fu[0]} f-counts+due=${fu[1]} f-encode-level=${fu[2]} f-refs-mem=${fu[3]} f-lin-encode+floor=${fu[4]} f-clones+erased+stack=${fu[5]} f-stand-hold=${fu[6]} f-adopt-cold=${fu[7]} f-restamp+seed=${fu[8]} f-lin-mark/drain=${fu[9]} f-lin-stack=${fu[10]} f-lin-sfilt-adopt=${fu[11]} f-job+spawn=${fu[12]} sf-renew=${g_sfa[0]} sf-take=${g_sfa[1]} sf-cover=${g_sfa[2]} sf-covered=${g_sfa[3]} sf-jobstart=${g_sfa[4]} sf-recover+view=${g_sfa[5]} sf-write=${g_sfa[6]} lsf-renew=${g_sfa[8]} lsf-cover=${g_sfa[9]} lsf-covered=${g_sfa[10]}]')
	}
}

fn store_ckpt_run(mut job CkptJob) {
	// P26X (2) tests: a job held at its start while the gate is set (the
	// window between a freeze and its adopt, made as long as a test needs)
	for stdatomic.load_u64(&g_ckpt_gate) != 0 {
		time.sleep(500 * time.microsecond)
	}
	t0 := time.sys_mono_now()
	cxstore.sync_defer_begin(job.defer_ms)
	cxstore.sync_level_begin(job.level)
	store_ckpt_work(mut job) or { job.err = err.msg() }
	if job.ul && job.err == '' {
		store_ckpt_publish_files(mut job)
	}
	cxstore.sync_level_end()
	cxstore.sync_defer_end()
	job.us_work = (time.sys_mono_now() - t0) / 1000
	fold_reg_exit(job.root)
	stdatomic.store_u64(&job.done, 1)
}

// ckpt_write writes one of the job's files. Every file but the job's last is
// synced plain (cxstore.image_sync); the last is flushed `full`, and on macOS
// its F_FULLFSYNC drains the drive's cache of all of them. Nothing the job
// wrote is named before the adoption, which renames only a job that finished
// (store.md §10.1, "One device flush per background job").
fn ckpt_write(mut job CkptJob, path string, content []u8, last bool) ! {
	mut f := os.create(path)!
	f.write(content) or {
		f.close()
		return err
	}
	f.flush()
	if last {
		job.cov_dev, job.cov_b0, _ = cxstore.sync_full_seen(f.fd)
	}
	ok := if last { cxstore.durable_sync(f.fd, .full) } else { cxstore.image_sync(f.fd) }
	f.close()
	if !ok {
		return error('fsync failed')
	}
	if last {
		job.n_full++
	} else {
		job.n_image++
	}
}

// ckpt_land — an image file, flushed `full` (a synchronous caller: the
// lineage seal lands a segment a failed job left only in memory).
fn ckpt_land(path string, img []u8) ! {
	tmp := path + '.tmp.ckpt.${os.getpid()}'
	store_write_bytes_sync(tmp, img) or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: write failed: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: rename failed: ${err.msg()}')
	}
}

// ckpt_land_image — the worker's image file, synced plain (ckpt_write). Its
// name is final at once, but no manifest or sidecar names it until the
// adoption renames the job's temps, after its last flush.
fn ckpt_land_image(mut job CkptJob, path string, img []u8) ! {
	tmp := path + '.tmp.ckpt.${os.getpid()}'
	ckpt_write(mut job, tmp, img, false) or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: write failed: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: rename failed: ${err.msg()}')
	}
}

// ckpt_open_spill opens the temp of an image the job streams to its file
// (cx-platform-store#17)
fn ckpt_open_spill(path string) !(ColdSpill, string) {
	tmp := path + '.tmp.ckpt.${os.getpid()}'
	sp := cold_spill_open(tmp, cold_spill_chunk) or {
		return error('${os.base(path)}: write failed: ${err.msg()}')
	}
	return sp, tmp
}

// ckpt_open_spill_chunk is ckpt_open_spill with the bytes the image keeps in
// memory before its whole blocks go to the file (P23X: a fold's ckpt_cklean_chunk)
fn ckpt_open_spill_chunk(path string, chunk int) !(ColdSpill, string) {
	tmp := path + '.tmp.ckpt.${os.getpid()}'
	sp := cold_spill_open(tmp, chunk) or {
		return error('${os.base(path)}: write failed: ${err.msg()}')
	}
	return sp, tmp
}

// ckpt_land_spill — a streamed image's temp, synced plain as
// ckpt_land_image's, renamed to its name
fn ckpt_land_spill(mut job CkptJob, mut sp ColdSpill, tmp string, path string) ! {
	sp.land() or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: write failed: ${err.msg()}')
	}
	job.n_image++
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('${os.base(path)}: rename failed: ${err.msg()}')
	}
}

// store_ckpt_work — the worker: no lock, no MemStore; immutable images only.
fn store_ckpt_work(mut job CkptJob) ! {
	job.ck.restart()
	mut gen := job.gen0
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for i, l in job.levels {
		if l.raw != unsafe { nil } {
			rimg := cold_refs_raw_encode(l.raw)
			rsum := ckpt_sum(rimg)
			path := os.join_path(job.root, job.names[i])
			job.fresh << path
			ckpt_land_image(mut job, path, rimg)!
			c := cold_refs_open(path, rsum)!
			job.opened << c
			levels << c
			names << job.names[i]
			sums << rsum
			continue
		}
		if l.im.mem {
			path := os.join_path(job.root, job.names[i])
			job.fresh << path
			ckpt_land_image(mut job, path, l.im.data)!
			c := cold_refs_open(path, job.sums[i])!
			job.opened << c
			levels << c
		} else {
			levels << l
		}
		names << job.names[i]
		sums << job.sums[i]
	}
	job.ck.to(ck_work_land)
	if job.full && ckpt_fold_ok(levels, job.cap, gen, job.gen0 + ckpt_gen_reserve) {
		// P23X (CX_2037_CKLEAN, store_cklean_2037.v): the rebase folds the stack
		// by byte merges, streamed, top two first, down to one base
		from := levels.clone()
		from_names := names.clone()
		from_sums := sums.clone()
		for levels.len >= 2 {
			name := cxpack_refs_prefix + '${gen:08}'
			gen++
			path := os.join_path(job.root, name)
			job.fresh << path
			mut sp, tmp := ckpt_open_spill_chunk(path, ckpt_cklean_chunk)!
			cold_merge_top_to(cold_stack_of(levels, names, sums), mut sp) or {
				sp.abort()
				os.rm(tmp) or {}
				return err
			}
			ckpt_land_spill(mut job, mut sp, tmp, path)!
			sum := sp.sum
			merged := cold_refs_open(path, sum)!
			job.opened << merged
			levels = levels[..levels.len - 2].clone()
			names = names[..names.len - 2].clone()
			sums = sums[..sums.len - 2].clone()
			levels << merged
			names << name
			sums << sum
		}
		job.ck.to(ck_work_full)
		if os.getenv('CX_2037_CKLEAN_VERIFY') == '1' {
			ckpt_fold_verify(from, from_names, from_sums, job.erased, job.cap, os.join_path(job.root,
				names[0]))
			job.ck.restart()
		}
	} else if job.full {
		// past the cap the base is written in chunks of the cap (cx-private#2036)
		mut imgs := store_cxpack_refs_encode_stack(cold_stack_of(levels, names, sums), job.erased,
			job.cap)
		levels = []
		names = []
		sums = []
		for mut img in imgs {
			sum := ckpt_sum(img)
			name := cxpack_refs_prefix + '${gen:08}'
			gen++
			path := os.join_path(job.root, name)
			job.fresh << path
			ckpt_land_image(mut job, path, img)!
			c := cold_refs_open(path, sum)!
			// cx-platform-store#17: the level is the mapped file now; the whole
			// image goes back to the allocator at once, not at a later cycle, so a
			// job's buffer does not overlap the writer's next batch
			unsafe { img.free() }
			job.opened << c
			levels << c
			names << name
			sums << sum
		}
		job.ck.to(ck_work_full)
	} else {
		for levels.len >= 3 && levels[levels.len - 2].size() <= 2 * levels[levels.len - 1].size()
			&& levels[levels.len - 2].size() + levels[levels.len - 1].size() <= job.cap {
			if gen >= job.gen0 + ckpt_gen_reserve {
				break
			}
			name := cxpack_refs_prefix + '${gen:08}'
			gen++
			path := os.join_path(job.root, name)
			job.fresh << path
			// cx-platform-store#17: the merged image streams to its file; the
			// job holds a chunk of it, not the whole image, while the writer
			// stages its next batch (P23X: a ckpt_cklean_chunk one with the
			// switch on)
			mut sp, tmp := ckpt_open_spill_chunk(path, ckpt_merge_chunk())!
			cold_merge_top_to(cold_stack_of(levels, names, sums), mut sp) or {
				sp.abort()
				os.rm(tmp) or {}
				return err
			}
			ckpt_land_spill(mut job, mut sp, tmp, path)!
			sum := sp.sum
			merged := cold_refs_open(path, sum)!
			job.opened << merged
			levels = levels[..levels.len - 2].clone()
			names = names[..names.len - 2].clone()
			sums = sums[..sums.len - 2].clone()
			levels << merged
			names << name
			sums << sum
		}
		job.ck.to(ck_work_merge)
	}
	mut hdr := '${cxpack_refs_header}\nS\t${sums[0]}\t${names[0]}\n'
	for i in 1 .. names.len {
		hdr += 'L\t${sums[i]}\t${names[i]}\n'
	}
	if job.mark {
		hdr += cxpack_wal_mark(job.wgen, job.wn)
	}
	man_tmp := os.join_path(job.root, cxpack_manifest) + '.tmp.ckpt.${os.getpid()}'
	// the manifest temp is the job's last file when it keeps no lineage
	ckpt_write(mut job, man_tmp, hdr.bytes(), !job.lin) or {
		os.rm(man_tmp) or {}
		return error('manifest header write failed: ${err.msg()}')
	}
	job.man_tmp = man_tmp
	job.out = levels
	job.out_names = names
	job.out_sums = sums
	job.ck.to(ck_work_manifest)
	if !job.lin {
		return
	}
	dir := os.dir(job.lin_path)
	mut lgen := job.lgen0
	mut segs := []&LinCold{}
	mut lnames := []string{}
	mut lsums := []string{}
	lin_head := if job.lh_job { lin_head_of(job.lh_feed, job.lh_floors, job.segs) } else { job.lin_head }
	for i, sg in job.segs {
		if sg.raw != unsafe { nil } {
			img := lin_raw_encode(sg.raw)
			sum := ckpt_sum(img)
			path := os.join_path(dir, job.lnames[i])
			job.lfresh << path
			ckpt_land_image(mut job, path, img)!
			c := lin_cold_open(path, sum)!
			job.lopened << c
			segs << c
			lnames << job.lnames[i]
			lsums << sum
			continue
		}
		if sg.im.mem {
			path := os.join_path(dir, job.lnames[i])
			job.lfresh << path
			ckpt_land_image(mut job, path, sg.im.data)!
			c := lin_cold_open(path, job.lsums[i])!
			job.lopened << c
			segs << c
		} else {
			segs << sg
		}
		lnames << job.lnames[i]
		lsums << job.lsums[i]
	}
	for segs.len >= 2 && segs[segs.len - 2].nacts <= 2 * segs[segs.len - 1].nacts
		&& segs[segs.len - 2].nacts + segs[segs.len - 1].nacts <= job.cap {
		if lgen >= job.lgen0 + ckpt_gen_reserve {
			break
		}
		lo := segs[segs.len - 2]
		hi := segs[segs.len - 1]
		mname := lin_cold_prefix + '${lgen:08}'
		lgen++
		path := os.join_path(dir, mname)
		job.lfresh << path
		// cx-platform-store#17: streamed to its file, as the refs merge
		mut sp, tmp := ckpt_open_spill_chunk(path, ckpt_merge_chunk())!
		lin_merge_to(lo, hi, mut sp) or {
			sp.abort()
			os.rm(tmp) or {}
			return err
		}
		ckpt_land_spill(mut job, mut sp, tmp, path)!
		msum := sp.sum
		mc := lin_cold_open(path, msum)!
		job.lopened << mc
		segs = segs[..segs.len - 2].clone()
		lnames = lnames[..lnames.len - 2].clone()
		lsums = lsums[..lsums.len - 2].clone()
		segs << mc
		lnames << mname
		lsums << msum
	}
	side := if cklean_on() {
		ckpt_side_bytes(lin_head, lnames, lsums, sums[sums.len - 1], job.lin_mark)
	} else {
		mut sb := []string{}
		sb << lin_head
		for i in 0 .. lnames.len - 1 {
			sb << 'G\t${lnames[i]}\t${lsums[i]}\n'
		}
		sb << 'C\t${lnames[lnames.len - 1]}\t${lsums[lsums.len - 1]}\t${sums[sums.len - 1]}\n'
		sb << job.lin_mark
		sb.join('').bytes()
	}
	side_tmp := job.lin_path + '.tmp.ckpt.${os.getpid()}'
	ckpt_write(mut job, side_tmp, side, true) or {
		os.rm(side_tmp) or {}
		return error('lineage sidecar write failed: ${err.msg()}')
	}
	job.side_tmp = side_tmp
	job.lout = segs
	job.lout_names = lnames
	job.lout_sums = lsums
	job.ck.to(ck_work_lineage)
}

// store_ckpt_poll — adopt a finished job (caller holds the op-lock).
fn store_ckpt_poll(mut ms MemStore) {
	if ms.ckpt_job != unsafe { nil } && stdatomic.load_u64(&ms.ckpt_job.done) != 0 {
		store_ckpt_adopt(mut ms)
		store_fold_quiet_mark(mut ms)
	}
}

// store_ckpt_join — wait for the job in flight and adopt it (caller holds
// the op-lock; the worker never takes it).
fn store_ckpt_join(mut ms MemStore) {
	if ms.ckpt_job == unsafe { nil } {
		return
	}
	// the op-lock is held: the job flushes for itself now (cx-platform-store#60)
	cxstore.sync_hurry_enter()
	for stdatomic.load_u64(&ms.ckpt_job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	cxstore.sync_hurry_exit()
	store_ckpt_adopt(mut ms)
	store_fold_quiet_mark(mut ms)
	// cx-private#2037 P32X: and its file sweep, when it is under way
	store_ckpt_sweep_wait(ms)
}

// store_ckpt_sweep_wait — until no checkpoint file sweep of the store runs
fn store_ckpt_sweep_wait(ms &MemStore) {
	for stdatomic.load_u64(&ms.ckpt_sweeps) != 0 {
		time.sleep(100 * time.microsecond)
	}
}

fn ckpt_close_refs(mut l ColdRefs) {
	l.close()
}

fn ckpt_close_lin(mut c LinCold) {
	c.close()
}

fn store_ckpt_adopt(mut ms MemStore) {
	// cx-private#2037 P24X: a leader's log append written after its lock is published first
	store_leadio_settle(mut ms)
	mut job := ms.ckpt_job
	ms.ckpt_job = unsafe { nil }
	store_ckpt_scratch_back(mut ms, job)
	job.ck.restart()
	t0 := time.sys_mono_now()
	if job.err == '' {
		ckpt_cover_check(mut job)
	}
	if job.ul {
		store_ckpt_adopt_ul(mut ms, mut job, t0)
		return
	}
	stdatomic.add_u64(&g_adopt_n, 1)
	stdatomic.add_u64(&g_adopt_lockops, 1) // the manifest rename
	// P24X step 1 READ: the adopt's time by step (us, on the ckpt-adopt trace line)
	mut au := [16]u64{}
	mut ta := t0
	for k in 0 .. 16 {
		g_sfa[k] = 0
	}
	mp := os.join_path(ms.root, cxpack_manifest)
	if job.err == '' {
		os.mv(job.man_tmp, mp) or { job.err = 'manifest rename failed: ${err.msg()}' }
	}
	ta = adopt_step(mut au, 0, ta)
	if job.err != '' {
		// nothing was renamed: the old manifest and sidecar stand, and the
		// in-memory stack is the whole state; the next checkpoint retries
		for mut l in job.opened {
			ckpt_close_refs(mut l)
		}
		for mut c in job.lopened {
			ckpt_close_lin(mut c)
		}
		for p in job.fresh {
			os.rm(p) or {}
		}
		for p in job.lfresh {
			os.rm(p) or {}
		}
		if job.man_tmp != '' {
			os.rm(job.man_tmp) or {}
		}
		if job.side_tmp != '' {
			os.rm(job.side_tmp) or {}
		}
		eprintln('cx store: ${ms.root}: background refs checkpoint failed (the refs stay in memory and in the log; the next checkpoint retries): ${job.err}')
		return
	}
	cxstore.held_replaced()
	// the image holds the log's first wn refs records — of THAT log: an
	// object-only seal since the freeze (a log with no unpersisted refs
	// seals itself) started a new generation whose records are all newer,
	// and the header's W line, naming the old one, applies to none of them
	lgen, _ := store_active_refs_gen_n(ms)
	if job.mark && lgen == job.wgen {
		ms.obj_pack.refs_persisted_upto(job.wn)
	} else if job.mark {
		store_ckpt_mark_sealing(mut ms, job)
	}
	nst := cold_stack_of(job.out, job.out_names, job.out_sums)
	ta = adopt_step(mut au, 1, ta)
	// P7X-FIX: no free reader between the levels' close and the swap
	cold_retire_begin()
	ta = adopt_step(mut au, 2, ta)
	mut closes := 0
	for mut l in ms.cold.levels {
		if !cold_holds(nst.levels, l) {
			sfilt_job_release(ms.cold.sfilt, voidptr(l))
			ckpt_close_refs(mut l)
			closes++
		}
	}
	for mut l in job.opened {
		if !cold_holds(nst.levels, l) {
			ckpt_close_refs(mut l)
			closes++
		}
	}
	ta = adopt_step(mut au, 3, ta)
	store_sfilt_adopt(mut ms, nst)
	ta = adopt_step(mut au, 4, ta)
	s2_store_census(ms, 'adopt')
	ta = adopt_step(mut au, 5, ta)
	// the written images hold the frozen stack's documents in their order: what a visit kept
	// stands (cx-platform-store#109 slice K)
	stand := store_col_stand_hold(mut ms)
	ta = adopt_step(mut au, 6, ta)
	ms.cold = nst
	cold_retire_end()
	ta = adopt_step(mut au, 7, ta)
	store_col_stand_restamp(mut ms, stand)
	ms.cold_unheaded = false // the manifest just renamed opens with the header
	ms.refs_crc = nst.top_sum()
	ta = adopt_step(mut au, 8, ta)
	store_cxpack_refs_sweep(ms.root, job.out_names)
	ta = adopt_step(mut au, 9, ta)
	job.ck.to(ck_adopt_refs)
	if job.lin {
		store_ckpt_adopt_lineage(mut ms, mut job, mut au)
		job.ck.to(ck_adopt_lineage)
	}
	ta = adopt_step(mut au, 10, ta)
	store_ck_done(&job.ck, job.full, false)
	stdatomic.add_u64(&g_adopt_hashes, int(g_sfa[12] + g_sfa[13]))
	if job.tr {
		eprintln('[fab-trace side=store step=ckpt-adopt full=${job.full} levels=${job.out_names.len} work-us=${job.us_work} adopt-us=${(time.sys_mono_now() - t0) / 1000} closes=${closes} a-rename=${au[0]} a-persisted+stack=${au[1]} a-retire-begin=${au[2]} a-closes=${au[3]} a-sfilt-adopt=${au[4]} a-census=${au[5]} a-stand-hold=${au[6]} a-swap+retire-end=${au[7]} a-restamp+crc=${au[8]} a-refs-sweep=${au[9]} a-lineage=${au[10]} (l-drain=${au[11]} l-side-write=${au[12]} l-closes=${au[13]} l-swap=${au[14]} l-dir-sweep=${au[15]}) sf-renew=${g_sfa[0]} sf-take=${g_sfa[1]} sf-cover=${g_sfa[2]} sf-covered=${g_sfa[3]} sf-jobstart=${g_sfa[4]} sf-recover+view=${g_sfa[5]} sf-write=${g_sfa[6]} lsf-renew=${g_sfa[8]} lsf-cover=${g_sfa[9]} lsf-covered=${g_sfa[10]}]')
	}
}

// cx-private#2037 P28X counters (tests): the seals begun (a worker's or the
// leader's own) and the most objects one of them carried
__global (
	g_seal_n        u64
	g_seal_objs_max int
)

fn store_seal_count(objs int) {
	g_seal_n++
	if objs > g_seal_objs_max {
		g_seal_objs_max = objs
	}
}

// store_ckpt_mark_sealing — cx-private#2037 P28X (CX_2037_SEALNOW): the log
// the job froze rotated beside it and is sealing — the image holds its first
// wn refs records, so the seal's queued manifest append carries only the
// ones past them (store_seal_release). Only that generation: a log made
// since holds none of the image's records.
fn store_ckpt_mark_sealing(mut ms MemStore, job &CkptJob) {
	if ms.obj_pack.sealing_on() && ms.obj_pack.sealing_gen() == job.wgen {
		ms.obj_pack.sealing_refs_persisted_upto(job.wn)
	}
}

// the longest a `full` checkpoint job waits for the leader's next log flush
// (tests change it). Nothing waits on the job but a join, which hurries it
// (its own flush at once), so the wait costs only an idle store's job its
// finish: a flush begun after the job's write ends within two flushes, ~10 ms
// alone on the device, but 20 ms let 7 of 12 jobs of a 3,200-append run flush
// for themselves beside eight test processes flushing the same drive.
__global g_ckpt_cover_ms = int(200)

// cx-private#2037 P33X counters (tests): the jobs that named their files, and
// those that named them with no `full` device flush begun after their last
// write and ended (must stay 0: a covered flush is never weaker than its own)
__global (
	g_ckpt_named     u64
	g_ckpt_named_bad u64
)

// ckpt_cover_check — the job is about to name its files: count it, and count
// it bad unless a `full` device flush begun after its last write has ended
fn ckpt_cover_check(mut job CkptJob) {
	if job.named || job.cov_dev == 0 {
		return
	}
	job.named = true
	_, e := cxstore.sync_full_seen_dev(job.cov_dev)
	stdatomic.add_u64(&g_ckpt_named, 1)
	$if macos {
		if e <= job.cov_b0 {
			stdatomic.add_u64(&g_ckpt_named_bad, 1)
		}
	}
}

// P24X counters (tests): adopts, and the file operations, level closes and
// filter covers an adopt made while it held the store lock
__global (
	// tests: while non-zero, a checkpoint's file sweep waits before it unlinks
	// (store_ckpt_sweep; cx-private#2037 P32X)
	g_ckpt_sweep_gate u64
	g_adopt_n       u64
	g_adopt_lockops u64
	g_adopt_covers  u64 // L1-A: of g_adopt_lockops, the filter covers (an SFSMALL adopt's own)
	g_freeze_n      u64 // P26X (2): freezes, and the encode us they made under the lock
	g_freeze_enc_us u64
	g_freeze_encodes u64 // the encodes (refs level, lineage tail) made under the freeze's lock
	g_freeze_lin_encodes u64 // ... the lineage tail's alone (P26X (2), its first half)
	g_ckpt_gate          u64 // tests: set, a job waits at its start (store_ckpt_run)
	g_freeze_refs_keys   u64 // P26X (2c): keys a raw refs freeze walked under the lock (lists, records)
)

// store_ckpt_publish_files — the job's last steps off the lock (P24X): the
// new refs stack is built, the manifest renamed into place (no manifest
// append runs while a checkpoint is in flight: a seal joins it first), and a
// log-riding lineage's sidecar likewise (its acts since the freeze are in the
// log past the sidecar's W record); a failed manifest rename is the job's
// error, as at the adopt
fn store_ckpt_publish_files(mut job CkptJob) {
	ckpt_cover_check(mut job)
	job.nst = cold_stack_of(job.out, job.out_names, job.out_sums)
	mp := os.join_path(job.root, cxpack_manifest)
	os.mv(job.man_tmp, mp) or {
		job.err = 'manifest rename failed: ${err.msg()}'
		return
	}
	job.renamed = true
	cxstore.held_replaced()
	if job.lin && job.rides && job.side_tmp != '' {
		job.nl = lin_stack_of(job.lout, job.lout_names, job.lout_sums)
		if _ := os.mv(job.side_tmp, job.lin_path) {
			job.side_renamed = true
			cxstore.held_replaced()
		}
	}
	// P26X: the newly capped levels' filter part, off the lock (the lineage
	// part over the job's segments, whichever adopt path takes them)
	if job.sfp_on {
		mut nst := job.nst
		nst.prep = sfprep_refs(job, nst)
		if job.lin && job.lout.len > 0 {
			job.lprep = sfprep_lin(job, job.lout, job.lout_names, job.lout_sums)
		}
		if job.side_renamed && job.nl != unsafe { nil } {
			mut nl := job.nl
			nl.prep = job.lprep
		}
	} else if job.sfs_hs {
		// M3: SFSMALL's cover shapes its table at the adopt; the keys' hashes
		// are computed here, off the lock
		mut nst := job.nst
		nst.prep = sfprep_hs_refs(job, nst)
		if job.lin && job.lout.len > 0 {
			job.lprep = sfprep_hs_lin(job, job.lout, job.lout_names)
		}
		if job.side_renamed && job.nl != unsafe { nil } {
			mut nl := job.nl
			nl.prep = job.lprep
		}
	}
}

// ckpt_gen_of — the generation a level / segment file name carries after
// `prefix` (8 digits), or -1
fn ckpt_gen_of(e string, prefix string) int {
	if !e.starts_with(prefix) || e.len < prefix.len + 8 {
		return -1
	}
	d := e[prefix.len..prefix.len + 8]
	for c in d {
		if c < `0` || c > `9` {
			return -1
		}
	}
	return d.int()
}

// store_ckpt_adopt_ul — the adopt with CX_2037_LEADIO=1 (P24X step 2):
// under the store lock only what the store's fields take — the refs records
// the image holds, the stacks swapped in, the crc; the retired levels are
// closed (once the free readers on them have left) and the files no stack
// names swept after the lock is let go, by the thread that lets it go.
fn store_ckpt_adopt_ul(mut ms MemStore, mut job CkptJob, t0 u64) {
	stdatomic.add_u64(&g_adopt_n, 1)
	if job.err != '' {
		// nothing was published: the old manifest and sidecar stand; the
		// job's files go after the lock (the next checkpoint retries)
		opened := job.opened
		lopened := job.lopened
		mut gone := []string{}
		gone << job.fresh
		gone << job.lfresh
		if job.man_tmp != '' && !job.renamed {
			gone << job.man_tmp
		}
		if job.side_tmp != '' {
			gone << job.side_tmp
		}
		store_post_unlock(mut ms, fn [opened, lopened, gone] () {
			for l in opened {
				mut x := l
				ckpt_close_refs(mut x)
			}
			for c in lopened {
				mut x := c
				ckpt_close_lin(mut x)
			}
			for p in gone {
				os.rm(p) or {}
			}
		})
		eprintln('cx store: ${ms.root}: background refs checkpoint failed (the refs stay in memory and in the log; the next checkpoint retries): ${job.err}')
		return
	}
	for k in 0 .. 16 {
		g_sfa[k] = 0
	}
	// P26X READ: the ul adopt by step (us; the ckpt-adopt line's u-* fields)
	mut au := [16]u64{}
	mut ta := t0
	// P23X (merge with P24X): no joined text of the active refs records under the lock
	lgen, _ := store_active_refs_gen_n(ms)
	if job.mark && lgen == job.wgen {
		ms.obj_pack.refs_persisted_upto(job.wn)
	} else if job.mark {
		store_ckpt_mark_sealing(mut ms, job)
	}
	nst := job.nst
	ta = adopt_step(mut au, 0, ta)
	mut retired := []&ColdRefs{}
	if ms.cold != unsafe { nil } {
		for l in ms.cold.levels {
			if !cold_holds(nst.levels, l) {
				sfilt_job_release(ms.cold.sfilt, voidptr(l))
				retired << l
			}
		}
	}
	for l in job.opened {
		if !cold_holds(nst.levels, l) && !cold_holds(retired, l) {
			retired << l
		}
	}
	ta = adopt_step(mut au, 1, ta)
	store_sfilt_adopt(mut ms, nst)
	ta = adopt_step(mut au, 2, ta)
	stand := store_col_stand_hold(mut ms)
	ms.cold = nst
	store_col_stand_restamp(mut ms, stand)
	ms.cold_unheaded = false // the manifest the job renamed opens with the header
	ms.refs_crc = nst.top_sum()
	ta = adopt_step(mut au, 3, ta)
	mut lretired := []&LinCold{}
	mut lin_ul := false
	if job.lin {
		if job.side_renamed && job.nl != unsafe { nil } {
			lin_ul = true
			// the acts since the freeze ride the log past the sidecar's W record
			store_lineage_drain(mut ms)
			ta = adopt_step(mut au, 4, ta)
			store_lineage_log_marked(mut ms, job.lmark_gen, job.lmark_n)
			ta = adopt_step(mut au, 5, ta)
			if ms.lin_cold != unsafe { nil } {
				for old in ms.lin_cold.segs {
					if !lin_holds(job.lout, old) {
						sfilt_job_release(ms.lin_cold.sfilt, voidptr(old))
						lretired << old
					}
				}
			}
			for c in job.lopened {
				if !lin_holds(job.lout, c) && !lin_holds(lretired, c) {
					lretired << c
				}
			}
			ta = adopt_step(mut au, 6, ta)
			store_sfilt_adopt_lin(mut ms, job.nl)
			ms.lin_cold = job.nl
			ta = adopt_step(mut au, 7, ta)
		} else {
			// a sidecar the acts are appended to: as before, under the lock
			mut lau := [16]u64{}
			stdatomic.add_u64(&g_adopt_lockops, 1)
			store_ckpt_adopt_lineage(mut ms, mut job, mut lau)
			ta = adopt_step(mut au, 8, ta)
		}
	}
	job.ck.to(ck_adopt_refs)
	store_ck_done(&job.ck, job.full, false)
	// the filter work this adopt did under the lock (covers)
	stdatomic.add_u64(&g_adopt_lockops, int(g_sfa[3] + g_sfa[10]))
	stdatomic.add_u64(&g_adopt_covers, int(g_sfa[3] + g_sfa[10]))
	// P26X: the key hashes this adopt computed under the lock (its covers)
	stdatomic.add_u64(&g_adopt_hashes, int(g_sfa[12] + g_sfa[13]))
	// a part no adopt took (its filter off) lets go of its memory
	mut nsx := job.nst
	sfprep_drop(nsx.prep)
	nsx.prep = unsafe { nil }
	sfprep_drop(job.lprep)
	job.lprep = unsafe { nil }
	t_swap := time.sys_mono_now()
	adopt_step(mut au, 9, ta)
	root := ms.root
	keep := job.out_names
	gmax := job.gen0 + ckpt_gen_reserve
	lin_dir := if lin_ul { os.dir(job.lin_path) } else { '' }
	lkeep := job.lout_names
	lgmax := job.lgen0 + ckpt_gen_reserve
	tr := job.tr
	sweeps := &ms.ckpt_sweeps
	openp := &ms.is_open
	store_post_unlock(mut ms, fn [retired, lretired, root, keep, gmax, lin_dir, lkeep, lgmax, tr, sweeps, openp] () {
		tp := time.sys_mono_now()
		// no free reader is left on a retired level when it closes
		cold_retire_begin()
		for l in retired {
			mut x := l
			ckpt_close_refs(mut x)
		}
		for c in lretired {
			mut x := c
			ckpt_close_lin(mut x)
		}
		cold_retire_end()
		// cx-private#2037 P32X: the files no stack names go on a thread of
		// their own (a directory listing and an unlink a retired file were
		// 3.5 % of a 1-writer append's thread, on the leader's turn before its
		// log write); registered first, as a fold worker is, so an open of the
		// root waits it out (store_fold_quiesce_root), and counted on the store
		// (a join and a close wait it out: store_ckpt_sweep_wait). A store the
		// adopt's close let go sweeps here, as before.
		fold_reg_enter(root)
		if unsafe { *openp } {
			stdatomic.add_u64(sweeps, 1)
			spawn store_ckpt_sweep(root, keep, gmax, lin_dir, lkeep, lgmax, sweeps)
		} else {
			store_ckpt_sweep(root, keep, gmax, lin_dir, lkeep, lgmax, unsafe { nil })
		}
		if tr {
			eprintln('[fab-trace side=store step=ckpt-adopt-post closes=${retired.len} lcloses=${lretired.len} post-us=${(time.sys_mono_now() - tp) / 1000}]')
		}
	})
	if tr {
		eprintln('[fab-trace side=store step=ckpt-adopt full=${job.full} levels=${job.out_names.len} work-us=${job.us_work} adopt-us=${(t_swap - t0) / 1000} ul=true sf-renew=${g_sfa[0]} sf-take=${g_sfa[1]} sf-cover=${g_sfa[2]} sf-covered=${g_sfa[3]} sf-jobstart=${g_sfa[4]} sf-recover+view=${g_sfa[5]} sf-write=${g_sfa[6]} lsf-renew=${g_sfa[8]} lsf-cover=${g_sfa[9]} lsf-covered=${g_sfa[10]} sf-hashes=${g_sfa[12]} lsf-hashes=${g_sfa[13]} sf-att=${g_sfa[14]} sf-fb=${g_sfa[15]} u-persisted=${au[0]} u-retired=${au[1]} u-sfilt=${au[2]} u-stand+swap+crc=${au[3]} u-lin-drain=${au[4]} u-lin-marked=${au[5]} u-lin-retired=${au[6]} u-lin-sfilt+swap=${au[7]} u-lin-sidecar=${au[8]} u-counts=${au[9]}]')
	}
}

// store_ckpt_sweep removes the checkpoint files no stack names under `root`
// (and the lineage's under `lin_dir`): a newer checkpoint's (a generation past
// the adopted job's reserve) are not this sweep's. It runs registered on the
// fold registry (the caller entered it) and, when `sweeps` is given, counted
// there (the caller added it).
fn store_ckpt_sweep(root string, keep []string, gmax int, lin_dir string, lkeep []string, lgmax int, sweeps &u64) {
	defer {
		fold_reg_exit(root)
		if sweeps != unsafe { nil } {
			stdatomic.sub_u64(sweeps, 1)
		}
	}
	// tests: a sweep held at its gate (an image taken while it runs)
	for stdatomic.load_u64(&g_ckpt_sweep_gate) != 0 {
		time.sleep(200 * time.microsecond)
	}
	for e in os.ls(root) or { []string{} } {
		if e.starts_with(cxpack_refs_prefix) && e !in keep && !e.starts_with(cxpack_sfilt_prefix) {
			g := ckpt_gen_of(e, cxpack_refs_prefix)
			if g >= 0 && g < gmax {
				os.rm(os.join_path(root, e)) or {}
			}
		}
	}
	if lin_dir != '' {
		for e in os.ls(lin_dir) or { []string{} } {
			if e.starts_with(lin_cold_prefix) && e !in lkeep {
				g := ckpt_gen_of(e, lin_cold_prefix)
				if g >= 0 && g < lgmax {
					os.rm(os.join_path(lin_dir, e)) or {}
				}
			}
		}
	}
}

// adopt_step — the time since `t` to step `k` of an adopt (us); the now
fn adopt_step(mut au [16]u64, k int, t u64) u64 {
	n := time.sys_mono_now()
	au[k] += (n - t) / 1000
	return n
}

fn store_ckpt_adopt_lineage(mut ms MemStore, mut job CkptJob, mut au [16]u64) {
	mut ta := time.sys_mono_now()
	// every act since the freeze follows the new sidecar's head, as the
	// sidecar appends always were: best-effort, not fsynced (a lost tail is
	// the position gap the next boot's density check catches)
	store_lineage_drain(mut ms)
	ta = adopt_step(mut au, 11, ta)
	mut recs := []string{cap: ms.advances.len}
	if !job.rides {
		// (cx-platform-store#25: on a log that carries the acts, every act
		// since the freeze is in it past the new sidecar's `W` record, or
		// staged for the next flush's append)
		for a in ms.advances {
			recs << store_lineage_act_record(a)
		}
	}
	mut ok := true
	if recs.len > 0 {
		if mut f := os.open_append(job.side_tmp) {
			f.write_string(recs.join('')) or { ok = false }
			f.close()
		} else {
			ok = false
		}
	}
	if ok {
		os.mv(job.side_tmp, job.lin_path) or { ok = false }
	}
	if !ok {
		os.rm(job.side_tmp) or {}
		for mut c in job.lopened {
			if ms.lin_cold == unsafe { nil } || !lin_holds(ms.lin_cold.segs, c) {
				ckpt_close_lin(mut c)
			}
		}
		for p in job.lfresh {
			os.rm(p) or {}
		}
		return
	}
	ta = adopt_step(mut au, 12, ta)
	cxstore.held_replaced()
	if job.rides {
		store_lineage_log_marked(mut ms, job.lmark_gen, job.lmark_n)
	}
	// P7X-FIX: no free reader between the segments' close and the swap
	cold_retire_begin()
	if ms.lin_cold != unsafe { nil } {
		for mut old in ms.lin_cold.segs {
			if !lin_holds(job.lout, old) {
				sfilt_job_release(ms.lin_cold.sfilt, voidptr(old))
				ckpt_close_lin(mut old)
			}
		}
	}
	for mut c in job.lopened {
		if !lin_holds(job.lout, c) {
			ckpt_close_lin(mut c)
		}
	}
	ta = adopt_step(mut au, 13, ta)
	mut nl := lin_stack_of(job.lout, job.lout_names, job.lout_sums)
	nl.prep = job.lprep // P26X: the job's lineage filter part
	store_sfilt_adopt_lin(mut ms, nl)
	ms.lin_cold = nl
	cold_retire_end()
	ta = adopt_step(mut au, 14, ta)
	dir := os.dir(job.lin_path)
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(lin_cold_prefix) && e !in job.lout_names {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
	adopt_step(mut au, 15, ta)
}

// store_cxpack_refs_encode_stack — the full rebase of a stack alone (the
// worker's; store_cxpack_refs_encode reads the hot tier too, which a frozen
// stack does not have).
fn store_cxpack_refs_encode_stack(st &ColdStack, erased [][]string, cap int) [][]u8 {
	keys := st.doc_keys()
	mut docs := []ColdDoc{cap: keys.len}
	for h in keys {
		root, blob := st.doc_root_blob(h) or { continue }
		docs << ColdDoc{
			key:  h
			root: root
			blob: blob
		}
	}
	anames := st.alias_names()
	mut als := []ColdAlias{cap: anames.len}
	for a in anames {
		v := st.alias_value(a) or { continue }
		als << ColdAlias{
			name:  a
			value: v
		}
	}
	return cold_refs_encode_chunks(docs, als, erased, cap)
}
