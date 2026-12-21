@[has_globals]
module store

// journal_run_seal_pool.v — https://github.com/cx-home/cx-platform-store/issues/224 S2 (DESIGN-224,
// issuecomment-7880541359 and the seal split issuecomment-7881152979): the background seal keeps
// pace with the appends.
//
// A job takes W seal bounds when the log holds that many and more than jrun_pool_at() (the
// worker is behind: jrun_bg_snapshot), one bound otherwise; only a job of more than one bound uses the pool, so a
// worker that keeps up seals as before and makes no helper's compressor state.
//
// One worker sealed every run of a job in turn: it read the log records, spliced their frames into
// run objects, compressed each (miniz, ~63 % of a seal) and hashed each blob (SHA-256). It sealed
// 126-143 MB of run records a second against the ~317 MB/s the 12 M row appends, so past
// jrun_steady_max() the appending thread sealed them itself (4 seals of ~127 MB at 12 M).
//
// The runs of a job are independent once it is known where each starts: a run object ends at
// jrun_max_frames frames, at a stream's sealed run, or where a record's frame does not chain onto
// the frame before (a seq gap, another prev-hash, another algo). So the job's thread PLANS them
// first, from each record's header and its ref's chain hash (jrun_pool_plan: no frame is
// written), and a pool of jrun_pool_width() threads splices, compresses and hashes one planned run
// object each (jrun_pool_task); the job's thread is one of them. The outputs go back into each
// stream's run order, so the adoption, the commit and the list are as before, and every blob is
// the bytes the job's thread alone writes (the same frames, the same compressor level: the codec
// is unchanged).
//
// A plan the splice refuses (a record holds fewer frames than its ref says, a run that does not
// chain where the plan has it chain, or ends where the plan has it go on) is sealed again on the
// job's thread alone (jrun_bg_work_one), which answers as it always did, its errors included.
import cxstore
import os
import sync

// jrun_pool_default — the pool's width, the job's own thread with it: the split puts ~88 % of a
// seal in the per-run work, so three threads seal ~2.4x one's rate on a job of three bounds (~9
// runs). DESIGN-224 S2 re-plan (b), issuecomment-7881755372: W = 3, each kept state 319 KB
const jrun_pool_default = 3
const jrun_pool_max = 3
const jrun_pool_env = os.getenv('CX_JRN_SEAL_POOL').int()

__global (
	// tests: the pool's width (0: CX_JRN_SEAL_POOL, else jrun_pool_default; 1: the job's thread
	// alone, as before #224)
	g_jrun_pool_w = int(0)
	// READ: the new run objects the adopted background seals made
	g_jrun_bg_runs = u64(0)
	// READ: the jobs a pool sealed, and the plans the splice refused (sealed again alone)
	g_jrun_pool_jobs    = u64(0)
	g_jrun_pool_refused = u64(0)
)

// jrun_pool_at — the unsealed run bytes from which a behind worker's job takes W bounds and the
// pool: half of jrun_steady_max() (64 MiB), the debt at which the worker is on its way to the
// cap where the appending thread seals. DESIGN-224 re-plan (b') (claims 02:38 ET 12-20): two
// bounds, and two rotations, are crossed at 768,000 records too, whose worker keeps under the cap
// (box-p ps224p3a t1: a pool there cost #197 L2 +1.5 MB); the 768k row's most backlog is read by
// journal_run_seal_bg_rows_186_test.v (APPEND-SEALS-224 'max backlog'). CX_JRN_SEAL_POOL_AT=<bytes>
// (a read) or g_jrun_pool_at (a test) sets another.
const jrun_pool_at_env = os.getenv('CX_JRN_SEAL_POOL_AT').i64()

__global g_jrun_pool_at = i64(0)

fn jrun_pool_at() i64 {
	if g_jrun_pool_at > 0 {
		return g_jrun_pool_at
	}
	if jrun_pool_at_env > 0 {
		return jrun_pool_at_env
	}
	return jrun_steady_max() / 2
}

// jrun_pool_width — the seal pool's threads (the job's own one of them)
fn jrun_pool_width() int {
	w := if g_jrun_pool_w > 0 {
		g_jrun_pool_w
	} else if jrun_pool_env > 0 {
		jrun_pool_env
	} else {
		jrun_pool_default
	}
	return if w > jrun_pool_max { jrun_pool_max } else { w }
}

// JrunPoolTask — one planned run object: from the frame `skip` of item `item0`'s record of stream
// `stream`, `frames` frames
struct JrunPoolTask {
	stream    int
	item0     int
	skip      int
	frames    int
	left      int // the stream's frames not spliced before it (sizes the blob, as a.left does)
	per_frame f64
	// the chain hash after its last frame, as the plan read it (the ref's head of the record it
	// ends at the end of); '' when it ends inside a record (its frame bound)
	want_head string
mut:
	out  JrunBgOut
	side []u8 // its frames' filter keys, encoded (out.side_at is 0 in it)
	err  string
}

// JrunPoolSlot — a stream's output in run order: a kept sealed ref (task -1) or a planned run
struct JrunPoolSlot {
	keep &JrnRunRef = unsafe { nil }
	task int        = -1
}

@[heap]
struct JrunPool {
mut:
	job   &JrunBgJob = unsafe { nil }
	tasks []JrunPoolTask
	slots [][]JrunPoolSlot // a job stream's slots
	raw   i64
	mu    &sync.Mutex = sync.new_mutex()
	next  int
	stop  bool
}

// JrunRecHead — a run record's header, as jrun_splice_record_in reads it
struct JrunRecHead {
	first_seq int
	pk        u8
	prev_at   int
	dlen      int
	algo      string // a view into the record
}

// jrun_rec_head — the header of run record `body` (jrun_splice_record_in's checks)
fn jrun_rec_head(body []u8) !JrunRecHead {
	b := &u8(body.data)
	n := body.len
	if n < 1 || unsafe { b[0] } != jrn_run_version {
		return error('journal run seal pool: not a run record')
	}
	_, _, t1 := jrun_strat(b, n, 1)
	if t1 < 0 {
		return error('journal run seal pool: short tenant')
	}
	_, _, s1 := jrun_strat(b, n, t1)
	if s1 < 0 {
		return error('journal run seal pool: short stream')
	}
	as0, an, a1 := jrun_strat(b, n, s1)
	if a1 < 0 {
		return error('journal run seal pool: short algo')
	}
	algo := jrun_view(body, as0, an)
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 {
		return error('journal run seal pool: algo ${algo}')
	}
	fs, f1 := jrun_uvat(b, n, a1)
	if f1 < 0 || fs > u64(max_i32) || fs < 1 || f1 >= n {
		return error('journal run seal pool: first seq')
	}
	pk := unsafe { b[f1] }
	pat := f1 + 1
	if pk == jrn_run_prev_digest && dlen > n - pat {
		return error('journal run seal pool: short prev-hash')
	}
	return JrunRecHead{
		first_seq: int(fs)
		pk:        pk
		prev_at:   pat
		dlen:      dlen
		algo:      algo
	}
}

// jrun_pool_plan — the job's run objects, planned from its records' headers (no frame written):
// a task a run object, a slot a stream output. Answers the plan's run objects.
fn jrun_pool_plan(mut job JrunBgJob, mut p JrunPool) !int {
	for si, s in job.streams {
		mut raw := i64(0)
		mut nf := i64(0)
		for it in s.items {
			if !it.sealed {
				raw += job.rr.read_len(it.log)
				nf += it.count
			}
		}
		p.raw += raw
		per_frame := if job.z_frame > 0 {
			job.z_frame * 1.06
		} else if nf > 0 {
			f64(raw) / f64(nf) * 0.3
		} else {
			f64(64)
		}
		mut left := int(nf)
		mut slots := []JrunPoolSlot{cap: s.items.len}
		// the run object open: its task, first seq, frames and algo
		mut cur := -1
		mut first := 0
		mut cnt := 0
		mut algo := ''
		mut last_head := '' // the chain hash after the record before
		for ii, it in s.items {
			if it.sealed {
				if cur >= 0 {
					p.tasks[cur] = JrunPoolTask{
						...p.tasks[cur]
						frames:    cnt
						want_head: last_head
					}
					cur = -1
				}
				slots << JrunPoolSlot{
					keep: it.ref
				}
				continue
			}
			if it.count <= 0 {
				continue // no frame: the splice writes nothing for it, the run goes on past it
			}
			body := job.rr.read(it.log)!
			h := jrun_rec_head(body)!
			if cur >= 0 {
				chained := first + cnt == h.first_seq && cnt < jrun_max_frames
					&& h.pk == jrn_run_prev_digest && h.algo == algo
					&& jrn_run_tag_is(last_head, h.algo, body[h.prev_at..h.prev_at + h.dlen])
				if !chained {
					p.tasks[cur] = JrunPoolTask{
						...p.tasks[cur]
						frames:    cnt
						want_head: last_head
					}
					cur = -1
				}
			}
			mut i := 0
			for i < it.count {
				if cur >= 0 && cnt >= jrun_max_frames {
					// its frame bound, inside the record (or at its start: a run of exactly
					// jrun_max_frames ends there whatever the next frame's prev-hash)
					p.tasks[cur] = JrunPoolTask{
						...p.tasks[cur]
						frames: cnt
						want_head: if i == 0 { last_head } else { '' }
					}
					cur = -1
				}
				if cur < 0 {
					cur = p.tasks.len
					p.tasks << JrunPoolTask{
						stream:    si
						item0:     ii
						skip:      i
						left:      left
						per_frame: per_frame
					}
					slots << JrunPoolSlot{
						task: cur
					}
					first = h.first_seq + i
					cnt = 0
					algo = h.algo.clone()
				}
				take := if it.count - i < jrun_max_frames - cnt {
					it.count - i
				} else {
					jrun_max_frames - cnt
				}
				cnt += take
				i += take
				left -= take
			}
			last_head = it.head
		}
		if cur >= 0 {
			p.tasks[cur] = JrunPoolTask{
				...p.tasks[cur]
				frames:    cnt
				want_head: last_head
			}
		}
		p.slots << slots
	}
	return p.tasks.len
}

// jrun_pool_task — one planned run object spliced, compressed and hashed by `acc` (the pool
// thread's splice, reading through its own reader `rr`)
fn jrun_pool_task(mut t JrunPoolTask, job &JrunBgJob, mut acc JrunSplice, mut rr cxstore.RunRecords) ! {
	s := job.streams[t.stream]
	acc.on = false
	acc.per_frame = t.per_frame
	acc.left = t.left
	acc.skip = t.skip
	acc.take = t.frames
	acc.side.clear()
	mut fin := []JrunSpliceOut{}
	mut k := t.item0
	for acc.take > 0 {
		if k >= s.items.len || s.items[k].sealed {
			return error('journal run seal pool: the run ends before its planned frames')
		}
		it := s.items[k]
		body := rr.read(it.log)!
		jrun_splice_record(mut acc, mut fin, body, it.count)!
		if fin.len > 0 || acc.skip > 0 {
			return error('journal run seal pool: the record does not hold the planned frames')
		}
		k++
	}
	if !acc.on {
		return error('journal run seal pool: no frame planned')
	}
	f := acc.finish()!
	if t.want_head != '' && f.head != t.want_head {
		return error('journal run seal pool: the run ends at another chain hash than its ref says')
	}
	t.out = jrun_bg_out(f)
	if f.side_n >= 0 {
		t.side = acc.side[f.side_at..f.side_at + f.side_n].clone()
		t.out = JrunBgOut{
			...t.out
			side_at: 0
		}
	}
}

// jrun_pool_run — a pool thread: planned run objects taken in order until none is left (or one
// failed: the plan is sealed again alone)
fn jrun_pool_run(mut p JrunPool) {
	job := p.job
	mut acc := jrun_splice_new()
	acc.live = job.dir
	acc.live_on = job.erased_on
	acc.plan = true
	mut rr := job.rr.twin()
	defer {
		acc.live_release()
		rr.close()
		acc.free()
	}
	for {
		p.mu.@lock()
		k := p.next
		p.next++
		stop := p.stop
		p.mu.unlock()
		if stop || k >= p.tasks.len {
			return
		}
		jrun_pool_task(mut p.tasks[k], job, mut acc, mut rr) or {
			acc.live_release()
			p.tasks[k].err = err.msg()
			p.mu.@lock()
			p.stop = true
			p.mu.unlock()
			return
		}
	}
}

// jrun_bg_pool — the job's run objects sealed by the pool (jrun_pool_width() threads, this one
// among them). Answers false where the job's thread seals it alone: a job of one run object, or
// a plan the splice refused (nothing of it is kept).
fn jrun_bg_pool(mut job JrunBgJob) bool {
	mut p := &JrunPool{
		job: job
	}
	nt := jrun_pool_plan(mut job, mut p) or { return false }
	if nt < 2 {
		return false
	}
	w := jrun_pool_width()
	helpers := (if nt < w { nt } else { w }) - 1
	mut ths := []thread{cap: helpers}
	for _ in 0 .. helpers {
		ths << spawn jrun_pool_run(mut p)
	}
	jrun_pool_run(mut p)
	ths.wait()
	for t in p.tasks {
		if t.err != '' || t.out.digest.len == 0 {
			g_jrun_pool_refused++
			return false
		}
	}
	// the outputs in each stream's run order; the filter keys in the job's `side` in that order
	mut side := []u8{}
	mut bytes := i64(0)
	mut frames := i64(0)
	for si, mut s in job.streams {
		mut out := []JrunBgOut{cap: p.slots[si].len}
		for sl in p.slots[si] {
			if sl.task < 0 {
				out << JrunBgOut{
					keep: sl.keep
				}
				continue
			}
			t := p.tasks[sl.task]
			mut o := t.out
			if o.side_n >= 0 {
				o = JrunBgOut{
					...o
					side_at: side.len
				}
				side << t.side
			}
			bytes += o.blob.len
			frames += o.count
			out << o
		}
		s.out = out
	}
	job.side = side
	job.blob_bytes = bytes
	job.blob_frames = frames
	job.raw = p.raw
	job.runs = nt
	g_jrun_pool_jobs++
	return true
}
