module store

// cx-private#2037 piece P26X step 1 (design-private2037v round 6; switch
// CX_2037_LEADIO=1, the precise table CX_2037_SFPREC=1): the checkpoint
// adopt's filter part off the store lock. The background checkpoint job
// hashes each level its merges newly capped and builds its entries as a
// sub-table of the precise filter; the adopt attaches it in O(1). Counted:
//   (i)   g_adopt_hashes — the key hashes an adopt computed while it held the
//         store lock: 0 with the switch on, > 0 off;
//   (ii)  after the attaches EVERY key of every capped level (refs and
//         lineage) answers present (0 false negatives over the whole level:
//         the lookup reads a level that holds it — for a key several levels
//         hold, the table names the newest),
//         and the share of absent keys a lookup reads a level for grows by
//         no more than 0.01 against today's cover;
//   (iii) each fallback forced — a doubling build took over, the slot moved
//         (refs; lineage) — counted, and it ends in today's covered state.
import code { caps_set_all }
import cx
import os
import sync.stdatomic
import time

fn spr_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn spr_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	spr_call('store-put-docs', [h, store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])])
}

fn spr_ms(n cx.Node) &MemStore {
	ms, _, ok := store_get_open(n)
	assert ok
	return ms
}

struct SprRun {
mut:
	adopts   u64
	hashes   u64
	khash    u64 // M3: key hashes computed under an adopt's lock
	fkhash   u64 // L1-A: of those, the freeze's (its lineage cover, LINRAW=0)
	prep     [8]u64
	rcapped  int // capped refs levels at the end
	lcapped  int // capped lineage segments at the end
	rcovered int
	lcovered int
	rkeys    int // keys read over the capped levels
	lkeys    int
	rfn      int // false negatives (a key whose level the filter does not name)
	lfn      int
	rfp      f64 // absent keys a lookup reads a covered level for (share)
	lfp      f64
	forced   int // injections made
}

// spr_misses — the keys (each with the capped levels holding it) for which
// the filter's plan reads none of those levels: a lookup would answer
// absent. A key several levels hold (a stream advanced in most segments)
// is named by the newest of them alone (the table's hot keys): reading that
// one level answers present.
fn spr_misses(t &SfpTable, v &PrecView, held map[u64][]int) int {
	mut n := 0
	for hh, at in held {
		p := sfp_plan(t, v, hh)
		if !at.any(p.reads(it)) {
			n++
		}
	}
	return n
}

fn spr_wait_job(ms &MemStore) {
	if ms.ckpt_job == unsafe { nil } {
		return
	}
	for stdatomic.load_u64(&ms.ckpt_job.done) == 0 {
		time.sleep(time.millisecond)
	}
}

// spr_inject — between a job's end and its adopt: make the adopt's check fail
// the way `what` says (once a prepared part is there to fail)
fn spr_inject(mut ms MemStore, what string) bool {
	job := ms.ckpt_job
	if job == unsafe { nil } || job.err != '' {
		return false
	}
	match what {
		'dbl' {
			if job.nst == unsafe { nil } || job.nst.prep == unsafe { nil }
				|| job.nst.prep.names.len == 0 || ms.cold == unsafe { nil }
				|| ms.cold.sfilt == unsafe { nil } || ms.cold.sfilt.job != unsafe { nil } {
				return false
			}
			mut st := ms.cold
			idx := st.capped_idx(store_cold_cap(ms))
			mut f := st.sfilt
			sfilt_job_start(mut f, idx.map(st.levels[it]), []&LinCold{}, idx.map(st.names[it]))
			sfilt_job_wait(f.job)
			return true
		}
		'slot' {
			if job.nst == unsafe { nil } || job.nst.prep == unsafe { nil }
				|| job.nst.prep.names.len == 0 || ms.cold == unsafe { nil }
				|| ms.cold.sfilt == unsafe { nil } || ms.cold.sfilt.pt == unsafe { nil } {
				return false
			}
			mut pt := ms.cold.sfilt.pt
			pt.begin_slot('spr-forced-slot', u64(1) << 60)
			return true
		}
		'lslot' {
			if job.lprep == unsafe { nil } || job.lprep.names.len == 0 || ms.lin_cold == unsafe { nil }
				|| ms.lin_cold.sfilt == unsafe { nil } || ms.lin_cold.sfilt.pt == unsafe { nil } {
				return false
			}
			mut pt := ms.lin_cold.sfilt.pt
			pt.begin_slot('spr-forced-lslot', u64(1) << 60)
			return true
		}
		else {}
	}
	return false
}

fn spr_rand(x0 u64) u64 {
	mut x := x0
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	return x
}

// spr_run — a document store with its lineage (merge cap 64, refs floor 12,
// background checkpoints), 48 rounds of 4 documents with names (a
// round's lineage tail stays under the cap: the jobs' merges cap segments), each
// flushed and its job joined; `inject` forces a fallback; then the filters
// are read over every key of every capped level
// L1-A (design-private2037y 13:22, RULING EXCEPT-2037 (b)): a run sets the
// switches it reads and puts back what it found — the landing env (SFSMALL,
// SFPREPJOB, ...) holds for the tests after it, ON and OFF
const spr_unset = '<unset>'

fn spr_env_set(kv map[string]string) map[string]string {
	mut old := map[string]string{}
	for k, v in kv {
		old[k] = os.getenv_opt(k) or { spr_unset }
		if v == spr_unset {
			os.unsetenv(k)
		} else {
			os.setenv(k, v, true)
		}
	}
	return old
}

fn spr_env_back(old map[string]string) {
	for k, v in old {
		if v == spr_unset {
			os.unsetenv(k)
		} else {
			os.setenv(k, v, true)
		}
	}
}

// spr_run_prec — a run of the SFPREC sub-table path (the precise table's job
// sub-tables): SFSMALL pinned off, whatever the env (SFSMALL's own contract is
// test_sfsmall_* below)
fn spr_run_prec(tag string, on bool, inject string) SprRun {
	old := spr_env_set({
		'CX_2037_SFSMALL': '0'
	})
	defer {
		spr_env_back(old)
	}
	return spr_run(tag, on, inject)
}

fn spr_run(tag string, on bool, inject string) SprRun {
	caps_set_all()
	old_env := spr_env_set({
		'CX_2037_LEADIO': if on { '1' } else { '0' }
		'CX_2037_SFPREC': '1'
	})
	defer {
		spr_env_back(old_env)
	}
	dir := os.join_path(os.temp_dir(), 'cx_sfprep_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms := spr_ms(h)
	assert ms.lineage_active && ms.lineage_path != ''
	ms.refs_floor = 12
	ms.cold_cap = 64
	ms.bg_ckpt = true
	mut r := SprRun{}
	a0 := g_adopt_n
	h0 := g_adopt_hashes
	kh0 := g_adopt_khash
	fk0 := g_freeze_khash
	p0 := g_sfprep
	mut n := 0
	for round in 0 .. 48 {
		spr_put(h, n, 4)
		n += 4
		store_cxpack_flush(mut ms) or { panic('flush ${round}: ${err.msg()}') }
		if inject != '' && r.forced == 0 {
			spr_wait_job(ms)
			if spr_inject(mut ms, inject) {
				r.forced++
			}
		}
		store_ckpt_join(mut ms)
	}
	r.adopts = g_adopt_n - a0
	r.hashes = g_adopt_hashes - h0
	r.khash = g_adopt_khash - kh0
	r.fkhash = g_freeze_khash - fk0
	for k in 0 .. 8 {
		r.prep[k] = g_sfprep[k] - p0[k]
	}
	cap := store_cold_cap(ms)
	mut x := u64(0x2545f4914f6cdd1d)
	// the refs stack: every key of every capped level answers present
	if ms.cold != unsafe { nil } {
		st := ms.cold
		idx := st.capped_idx(cap)
		r.rcapped = idx.len
		if st.sfilt != unsafe { nil } && st.sfilt.pt != unsafe { nil } {
			mut held := map[u64][]int{}
			for i in idx {
				if i < st.cov.len && st.cov[i] {
					r.rcovered++
				}
				for hh in sfilt_refs_hashes(st.levels[i]) {
					r.rkeys++
					held[hh] << i
				}
			}
			r.rfn = spr_misses(st.sfilt.pt, &st.pv, held)
			mut fp := 0
			for _ in 0 .. 20000 {
				x = spr_rand(x)
				p := sfp_plan(st.sfilt.pt, &st.pv, x)
				if p.all || p.want.len > 0 {
					fp++
				}
			}
			r.rfp = f64(fp) / 20000.0
		}
	}
	if ms.lin_cold != unsafe { nil } {
		st := ms.lin_cold
		mut held := map[u64][]int{}
		for i, sg in st.segs {
			if 2 * sg.nacts >= cap && sg.v3 {
				r.lcapped++
				if i < st.cov.len && st.cov[i] {
					r.lcovered++
				}
				for hh in sfilt_lin_hashes(sg) {
					r.lkeys++
					held[hh] << i
				}
			}
		}
		if st.sfilt != unsafe { nil } && st.sfilt.pt != unsafe { nil } {
			r.lfn = spr_misses(st.sfilt.pt, &st.pv, held)
		}
		if st.sfilt != unsafe { nil } && st.sfilt.pt != unsafe { nil } {
			mut fp := 0
			for _ in 0 .. 20000 {
				x = spr_rand(x)
				p := sfp_plan(st.sfilt.pt, &st.pv, x)
				if p.all || p.want.len > 0 {
					fp++
				}
			}
			r.lfp = f64(fp) / 20000.0
		}
	}
	if ms.lin_cold != unsafe { nil } {
		eprintln('[p26x sfprep ${tag}] lin segs nacts=${ms.lin_cold.segs.map(it.nacts)} refs sizes=${if ms.cold != unsafe { nil } { ms.cold.levels.map(it.size()) } else { []int{} }}')
	}
	spr_call('store-close', [h])
	eprintln('[p26x sfprep ${tag}] on=${on} inject=${inject} forced=${r.forced} adopts=${r.adopts} hashes-under-lock=${r.hashes} khash-under-lock=${r.khash} att=${r.prep[0]}/${r.prep[4]} fb-dbl=${r.prep[1]}/${r.prep[5]} fb-slot=${r.prep[2]}/${r.prep[6]} fb-other=${r.prep[3]}/${r.prep[7]} refs capped=${r.rcapped} covered=${r.rcovered} keys=${r.rkeys} fn=${r.rfn} fp=${r.rfp} lin capped=${r.lcapped} covered=${r.lcovered} keys=${r.lkeys} fn=${r.lfn} fp=${r.lfp}')
	return r
}

fn spr_covered_whole(r SprRun) {
	assert r.rcapped > 0 && r.rcovered == r.rcapped, 'refs: ${r.rcovered} of ${r.rcapped} capped levels covered'
	assert r.lcapped > 0 && r.lcovered == r.lcapped, 'lineage: ${r.lcovered} of ${r.lcapped} capped segments covered'
	assert r.rkeys > 0 && r.rfn == 0, 'refs: ${r.rfn} false negatives of ${r.rkeys} keys'
	assert r.lkeys > 0 && r.lfn == 0, 'lineage: ${r.lfn} false negatives of ${r.lkeys} keys'
}

// (i) + (ii): on, no key is hashed under an adopt's lock, the capped levels
// come from the jobs' sub-tables, every key answers present, and absent keys
// read no more than today's cover (+0.01)
fn test_an_adopt_hashes_no_key_under_the_lock_and_every_key_answers() {
	on := spr_run_prec('on', true, '')
	off := spr_run_prec('off', false, '')
	assert off.hashes > 0, 'off: no key hashed under the lock (${off.hashes}): the base has no cover to cut'
	assert on.adopts >= 8, 'too few adopts: ${on.adopts}'
	assert on.hashes == 0, 'on: ${on.hashes} key hashes under an adopt lock in ${on.adopts} adopts'
	assert on.prep[0] > 0, 'on: no refs level attached from a job sub-table'
	assert on.prep[4] > 0, 'on: no lineage segment attached from a job sub-table'
	spr_covered_whole(on)
	spr_covered_whole(off)
	assert on.rfp <= off.rfp + 0.01, 'refs absent-key reads ${on.rfp} vs today ${off.rfp}'
	assert on.lfp <= off.lfp + 0.01, 'lineage absent-key reads ${on.lfp} vs today ${off.lfp}'
}

// (iii) a doubling build that took over the refs filter before the adopt: the
// prepared levels fall back to the cover, counted, and end covered
fn test_a_doubling_take_falls_back_to_the_cover() {
	r := spr_run_prec('dbl', true, 'dbl')
	assert r.forced == 1, 'no prepared refs level to force a doubling over'
	assert r.prep[1] > 0, 'the doubling fallback was not counted: ${r.prep}'
	assert r.hashes > 0, 'a fallback covers under the lock (today)'
	spr_covered_whole(r)
}

// (iii) a slot taken between the freeze and the adopt (refs)
fn test_a_moved_refs_slot_falls_back_to_the_cover() {
	r := spr_run_prec('slot', true, 'slot')
	assert r.forced == 1, 'no prepared refs level to move the slot under'
	assert r.prep[2] > 0, 'the slot fallback was not counted: ${r.prep}'
	spr_covered_whole(r)
}

// (iii) a lineage seal that took the slot (the lineage table)
fn test_a_moved_lineage_slot_falls_back_to_the_cover() {
	r := spr_run_prec('lslot', true, 'lslot')
	assert r.forced == 1, 'no prepared lineage segment to move the slot under'
	assert r.prep[6] > 0, 'the lineage slot fallback was not counted: ${r.prep}'
	spr_covered_whole(r)
}

// CX_2037_SFSMALL=1 keeps today's path: the adopt covers (no job sub-table)
fn test_sfsmall_keeps_todays_cover() {
	old := spr_env_set({
		'CX_2037_SFSMALL':   '1'
		'CX_2037_SFPREPJOB': '0'
	})
	defer {
		spr_env_back(old)
	}
	r := spr_run('small', true, '')
	assert r.prep[0] == 0 && r.prep[4] == 0, 'SFSMALL attached: ${r.prep}'
	assert r.hashes > 0
	spr_covered_whole(r)
}

// M3 (design-private2037x 08:14, CX_2037_SFPREPJOB=1 with CX_2037_SFSMALL=1):
// the job hashes the newly capped levels' keys off the lock; the adopt's
// cover computes no key hash under the lock, and the filter answers as the
// switch off does (every key present, the same absent-key reads)
fn test_sfsmall_prepjob_hashes_no_key_under_the_lock() {
	// written over LEADIO's raw freeze (REFSRAW / LINRAW =1; off by default since
	// the landing defaults): pinned so;
	// the landing env's encoding freeze is the twin below
	old := spr_env_set({
		'CX_2037_SFSMALL':   '1'
		'CX_2037_SFPREPJOB': '0'
		'CX_2037_REFSRAW':   '1'
		'CX_2037_LINRAW':    '1'
	})
	defer {
		spr_env_back(old)
	}
	off := spr_run('smalloff', true, '')
	os.setenv('CX_2037_SFPREPJOB', '1', true)
	on := spr_run('smallj', true, '')
	assert off.khash > 0, 'off: no key hashed under the lock (${off.khash}): no cover to cut'
	assert on.adopts >= 8, 'too few adopts: ${on.adopts}'
	assert on.khash == 0, 'on: ${on.khash} key hashes computed under an adopt lock in ${on.adopts} adopts'
	spr_covered_whole(on)
	spr_covered_whole(off)
	assert on.rkeys == off.rkeys && on.lkeys == off.lkeys, 'keys ${on.rkeys}/${on.lkeys} vs ${off.rkeys}/${off.lkeys}'
	assert on.rfp == off.rfp, 'refs absent-key reads ${on.rfp} vs off ${off.rfp}'
	assert on.lfp == off.lfp, 'lineage absent-key reads ${on.lfp} vs off ${off.lfp}'
}

// L1-A (the landing env's REFSRAW=0 LINRAW=0): with the freeze encoding its
// refs level and lineage tail in memory (no raw level / segment), the job still
// hashes every newly capped level's keys — the in-memory lineage tail the job
// lands is new to the filter like a raw one — so the SFSMALL adopt computes no
// key hash under the lock either, and answers as the switch off does
fn test_sfsmall_prepjob_hashes_no_key_under_the_lock_with_the_freeze_encoding() {
	old := spr_env_set({
		'CX_2037_SFSMALL':   '1'
		'CX_2037_SFPREPJOB': '0'
		'CX_2037_REFSRAW':   '0'
		'CX_2037_LINRAW':    '0'
	})
	defer {
		spr_env_back(old)
	}
	off := spr_run('smalloffe', true, '')
	os.setenv('CX_2037_SFPREPJOB', '1', true)
	on := spr_run('smallje', true, '')
	assert off.khash > 0, 'off: no key hashed under the lock (${off.khash}): no cover to cut'
	assert on.adopts >= 8, 'too few adopts: ${on.adopts}'
	// the freeze encodes its lineage tail under its lock and covers it there (as
	// SFSMALL off does): those hashes are the freeze's, not an adopt's
	assert on.khash - on.fkhash == 0, 'on: ${on.khash - on.fkhash} key hashes computed under an adopt lock in ${on.adopts} adopts (REFSRAW=0 LINRAW=0; the freeze ${on.fkhash})'
	assert on.fkhash == off.fkhash, 'the freeze hashed ${on.fkhash} with the job prep vs ${off.fkhash} without'
	spr_covered_whole(on)
	spr_covered_whole(off)
	assert on.rkeys == off.rkeys && on.lkeys == off.lkeys, 'keys ${on.rkeys}/${on.lkeys} vs ${off.rkeys}/${off.lkeys}'
	assert on.rfp == off.rfp, 'refs absent-key reads ${on.rfp} vs off ${off.rfp}'
	assert on.lfp == off.lfp, 'lineage absent-key reads ${on.lfp} vs off ${off.lfp}'
}
