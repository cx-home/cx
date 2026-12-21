// vtest retry: 0
module store

// journal_run_seal_pool_224_test.v — https://github.com/cx-home/cx-platform-store/issues/224 S2
// (DESIGN-224): a background seal's run objects spliced, compressed and hashed by a pool of
// threads (journal_run_seal_pool.v) are the run objects the job's thread alone makes:
//   (1) one snapshot of a log of two streams (pages of 3,000 frames: run objects end inside a
//       record at jrun_max_frames, and at a record's end), after a seal of the log before it, is
//       sealed by the job's thread alone (pool width 1) and by the pool (widths 2 and 3): every stream's
//       outputs (kept refs, first seq, count, chain hash, blob SHA-256, blob bytes, filter keys)
//       are equal, the pool sealed it (g_jrun_pool_jobs) and refused no plan;
//   (2) the same with an erased set in the store (the splice reads the directory's erased set
//       under its read lock from every pool thread);
//   (3) a plan the splice refuses (a ref whose chain hash is not its record's) is sealed by the
//       job's thread alone, with the same outputs;
//   (4) a late log (the worker behind) holding W seal bounds or more, and jrun_pool_at() bytes or
//       more, gives a job W bounds; with fewer, one bound (DESIGN-224 re-plan (a) and (ii)).
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import os
import sync.stdatomic

const jp_tenant = 'tenant-1'

fn jp_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_pool_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jp_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jp_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jp_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jp_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
}

// jp_page — one append-all of n events on `stream` ('' the default)
fn jp_page(j cx.Node, from int, n int, stream string) {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:all${from % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << jp_event(i)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn jp_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// jp_outs — a job's outputs, one line a run (blobs by their SHA-256), and its filter keys
fn jp_outs(job &JrunBgJob) []string {
	mut out := []string{}
	for s in job.streams {
		for o in s.out {
			if o.keep != unsafe { nil } {
				out << '${s.key.replace('\x00', '/')} keep ${o.keep.sealed}'
				continue
			}
			side := if o.side_n >= 0 {
				sha256.hexhash(job.side[o.side_at..o.side_at + o.side_n].bytestr())
			} else {
				'-'
			}
			out << '${s.key.replace('\x00', '/')} ${o.first_seq}+${o.count} ${o.head} ${o.digest.hex()} ${o.blob.len} B side ${side}'
		}
	}
	out << 'bytes ${job.blob_bytes} frames ${job.blob_frames} raw ${job.raw} runs ${job.runs}'
	return out
}

// jp_seal — the store's log sealed from one snapshot at pool width w (the job not adopted)
fn jp_seal(mut ms MemStore, w int) []string {
	g_jrun_pool_w = w
	defer {
		g_jrun_pool_w = 0
	}
	mut job := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	job.bounds = w // a job of w bounds: the pool's (a whole log here, not a late one)
	jrun_bg_work(mut job) or { panic(err) }
	job.rr.close()
	return jp_outs(job)
}

// jp_log — two streams: pages of 3,000 on the default stream, of 700 on sync/x
fn jp_log(j cx.Node, from int, pages int) int {
	mut i := from
	for _ in 0 .. pages {
		jp_page(j, i, 3000, '')
		i += 3000
		jp_page(j, i, 700, 'sync/x')
		i += 700
	}
	return i
}

fn jp_same(serial []string, pool []string, what string) {
	assert serial.len == pool.len, '${what}: ${pool.len} pool outputs, ${serial.len} alone\n  alone ${serial}\n  pool  ${pool}'
	for k, l in serial {
		assert pool[k] == l, '${what}: output ${k}\n  alone ${l}\n  pool  ${pool[k]}'
	}
}

fn test_the_pool_seals_what_the_job_thread_seals_224() {
	root := jp_root('same')
	g_jrun_seal_bytes = 1 << 30 // no seal but the ones this case makes
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jp_open('file://${root}/s')
	mut ms := jp_ms(j)
	// sealed runs first (adopted alone), then the log's
	mut next := jp_log(j, 1, 2)
	ms.obj_pack.leadio_settle() or { panic(err) }
	g_jrun_pool_w = 1
	assert jrun_seal_bg_begin(mut ms)
	assert jrun_seal_bg_join(mut ms) or { panic(err) }
	g_jrun_pool_w = 0
	next = jp_log(j, next, 4)
	ms.obj_pack.leadio_settle() or { panic(err) }
	jobs0, ref0 := g_jrun_pool_jobs, g_jrun_pool_refused
	alone := jp_seal(mut ms, 1)
	assert g_jrun_pool_jobs == jobs0, 'width 1 used the pool'
	pool := jp_seal(mut ms, 3)
	eprintln('seal-pool 224 (1): ${alone.len - 1} outputs, ${alone.last()}; pool jobs ${g_jrun_pool_jobs - jobs0}, refused ${g_jrun_pool_refused - ref0}')
	assert g_jrun_pool_jobs == jobs0 + 1, 'the pool did not seal the job'
	assert g_jrun_pool_refused == ref0, 'the pool refused its plan'
	jp_same(alone, pool, '(1)')
	// a run ends inside a record (3,000-frame records, 4,096-frame runs: the next starts there)
	assert alone.filter(it.contains('+4096 ')).len >= 1, 'no run at the frame bound: ${alone}'
	assert alone.len >= 4, 'fewer than 3 runs: ${alone}'
	// the pool at width 2 too
	jp_same(alone, jp_seal(mut ms, 2), '(1) width 2')
	// adopted from the pool (a job of three bounds): every record reads back after a reopen
	g_jrun_pool_w = 3
	mut job := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	job.bounds = 3
	jrun_bg_set(ms, job)
	stdatomic.add_u64(&g_jrun_bg_live, 1)
	jobs1 := g_jrun_pool_jobs
	jrun_bg_run(mut job)
	assert g_jrun_pool_jobs == jobs1 + 1
	assert jrun_seal_bg_join(mut ms) or { panic(err) }
	g_jrun_pool_w = 0
	jj, _, _ := jrn_get_open(j)
	_, last := jrn_run_span(jj.store_id, jp_tenant, '')
	_, lastx := jrn_run_span(jj.store_id, jp_tenant, 'sync/x')
	jp_close(j)
	j2 := jp_open('file://${root}/s')
	jj2, _, _ := jrn_get_open(j2)
	_, last2 := jrn_run_span(jj2.store_id, jp_tenant, '')
	_, lastx2 := jrn_run_span(jj2.store_id, jp_tenant, 'sync/x')
	assert last == 18000 && lastx == 4200, 'spans ${last} / ${lastx}'
	assert last2 == last && lastx2 == lastx, 'reopened: ${last2} / ${lastx2} of ${last} / ${lastx}'
	e := jrn_run_entry_at(jj2.store_id, jp_tenant, '', 9001) or { panic('no entry 9001') }
	assert render_canonical(e).contains('seq=9001'), render_canonical(e)
	jp_close(j2)
	_ = next
}

fn test_the_pool_reads_the_erased_set_224() {
	root := jp_root('erased')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jp_open('file://${root}/s')
	mut ms := jp_ms(j)
	jj, _, _ := jrn_get_open(j)
	mut dir := jrn_run_dir(jj.store_id, true)
	skey := jrn_run_key(jp_tenant, '')
	dir.mu.lock()
	for i in 0 .. 500 {
		a := '${cx.cx_default_hash_algo}:${sha256.hexhash('jp-${i}')}'
		dir.erased_put(a)
		dir.erased_at[jrun_erase_key(a, skey)] = 1
	}
	dir.mu.unlock()
	g_jrun_erased_n += 500
	defer {
		g_jrun_erased_n -= 500
	}
	jp_log(j, 1, 3)
	ms.obj_pack.leadio_settle() or { panic(err) }
	jobs0, ref0 := g_jrun_pool_jobs, g_jrun_pool_refused
	alone := jp_seal(mut ms, 1)
	pool := jp_seal(mut ms, 3)
	assert g_jrun_pool_jobs == jobs0 + 1 && g_jrun_pool_refused == ref0
	jp_same(alone, pool, '(2)')
	jp_close(j)
}

fn test_a_refused_plan_seals_alone_224() {
	root := jp_root('refused')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jp_open('file://${root}/s')
	mut ms := jp_ms(j)
	jp_log(j, 1, 3)
	ms.obj_pack.leadio_settle() or { panic(err) }
	alone := jp_seal(mut ms, 1)
	// a snapshot whose first record's ref names another chain hash: the plan ends a run there
	// (or chains where the splice does not); the splice refuses it and the job's thread seals
	g_jrun_pool_w = 3
	mut job := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	job.bounds = 3
	for k, s in job.streams {
		if s.items.len > 1 {
			mut items := s.items.clone()
			items[0] = JrunBgItem{
				...items[0]
				head: 'sha2-256:' + '0'.repeat(64)
			}
			job.streams[k] = &JrunBgStream{
				key:   s.key
				items: items
			}
		}
	}
	ref0 := g_jrun_pool_refused
	jrun_bg_work(mut job) or { panic(err) }
	job.rr.close()
	g_jrun_pool_w = 0
	assert g_jrun_pool_refused == ref0 + 1, 'the pool kept a plan the splice refuses'
	jp_same(alone, jp_outs(job), '(3)')
	jp_close(j)
}

fn test_a_behind_log_gives_a_job_w_bounds_224() {
	root := jp_root('bounds')
	bound := i64(64 * 1024)
	g_jrun_seal_bytes = bound
	g_jrun_seal_first = 1 << 30 // late: no seal comes due before the log's rotation
	defer {
		g_jrun_seal_bytes = 0
		g_jrun_seal_first = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	assert jrun_seal_late()
	j := jp_open('file://${root}/s')
	mut ms := jp_ms(j)
	// pages of 700 (a record ~85 KB) until the log holds 2.5 bounds: one bound a job
	mut i := 1
	for ms.obj_pack.run_log_bytes() < bound * 5 / 2 {
		jp_page(j, i, 700, '')
		i += 700
		ms.obj_pack.leadio_settle() or { panic(err) }
	}
	g_jrun_pool_w = 3
	g_jrun_pool_at = 3 * bound
	defer {
		g_jrun_pool_w = 0
		g_jrun_pool_at = 0
	}
	if ms.obj_pack.run_log_bytes() < 3 * bound {
		mut j1 := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
		assert j1.bounds == 1, '${j1.bounds} bounds at ${ms.obj_pack.run_log_bytes()} B of runs'
		j1.rr.close()
	}
	for ms.obj_pack.run_log_bytes() < bound * 5 {
		jp_page(j, i, 700, '')
		i += 700
		ms.obj_pack.leadio_settle() or { panic(err) }
	}
	mut j3 := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	mut raw := i64(0)
	for k in 0 .. j3.n {
		raw += j3.rr.read_len(k)
	}
	eprintln('seal-pool 224 (4): log ${ms.obj_pack.run_log_bytes()} B, job ${j3.bounds} bounds, ${j3.n} records, ${raw} B')
	assert j3.bounds == 3
	assert raw >= 3 * bound && raw < 3 * bound + 200 * 1024, 'the job took ${raw} B for 3 bounds of ${bound}'
	j3.rr.close()
	// below the pool's backlog bound (re-plan (ii)) a job stays at one bound
	g_jrun_pool_at = ms.obj_pack.run_log_bytes() + 1
	mut jb := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	assert jb.bounds == 1, 'below jrun_pool_at: ${jb.bounds} bounds'
	jb.rr.close()
	g_jrun_pool_at = 3 * bound
	g_jrun_pool_w = 1
	mut j1 := jrun_bg_snapshot(mut ms) or { panic('no snapshot') }
	assert j1.bounds == 1, 'pool width 1: ${j1.bounds} bounds'
	j1.rr.close()
	jp_close(j)
}
