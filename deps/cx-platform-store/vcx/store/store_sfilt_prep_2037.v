@[has_globals]
module store

import sync.stdatomic

// cx-private#2037 P26X (switch CX_2037_LEADIO=1 with the precise table,
// CX_2037_SFPREC=1): the checkpoint adopt's FILTER PART off the store lock.
// The adopt covered each level the job's merges newly capped under the lock:
// every key of the level hashed and placed in the stack filter (refs cover
// 120-304 ms, lineage cover 53-114 ms an adopt on the W2 kit). Now the
// background checkpoint job hashes each newly capped level and builds its
// entries as a sub-table of the precise filter (SfpSub) naming the slots the
// table's next indexes will be — the table only grows at adopts and lineage
// seals, all under the lock — and the adopt attaches it in O(1): it opens
// the slots (checked: the filter is the one the freeze saw and its next slot
// index is the one the job built for) and links the sub-table in. A mismatch
// — a doubling build took over (sfilt_take_job), a lineage seal or another
// adopt took the slot, the table broke — falls back to today's cover,
// counted (g_sfprep, the trace line's sf-fb). With no filter yet the job
// builds the whole one off the lock (as the first cover would) and the adopt
// takes it. The Bloom (CX_2037_SFPREC unset) keeps today's cover, and so does
// CX_2037_SFSMALL=1 (pp2037-p18xa3's small-filter arm: its table is shaped
// at the adopt; store_sfprep_2037_test's test_sfsmall_keeps_todays_cover).
@[heap]
struct SfPrep {
mut:
	sf     voidptr // the stack filter the freeze adopted (nil: none then)
	base   int     // its table's next slot index at the freeze
	names  []string
	sums   []string
	counts []int
	subs   []&SfpSub
	hot    map[u64]int
	nkeys  int
	hs     [][]u64       // kept for the key files (CX_2037_SFOPEN) only
	// M3 (CX_2037_SFPREPJOB with CX_2037_SFSMALL): hashes only — `names`'
	// keys hashed by the job (`hs`), placed by the adopt's cover
	hs_only bool
	whole  &StackFilter = unsafe { nil } // built off the lock when sf was nil
}

// counted (tests; cumulative): 0 refs levels attached, 1 refs fallbacks (a
// doubling took over), 2 refs fallbacks (the slot moved / the table broke),
// 3 refs fallbacks (other: the filter appeared, a name covered already);
// 4..7 the same for the lineage segments. g_adopt_hashes: the key hashes the
// adopts computed while they held the store lock (their covers).
__global (
	g_sfprep       [8]u64
	g_adopt_hashes u64
	// M3 (design-private2037x 08:14): the key hashes an adopt's cover
	// COMPUTED under the store lock (a level's keys walked and hashed), apart
	// from the keys it placed (g_adopt_hashes)
	g_adopt_khash u64
	// L1-A: of g_adopt_khash, the hashes the FREEZE's lineage cover computed
	// (under the freeze's lock: with CX_2037_LINRAW=0 the tail it encoded in
	// memory is capped at once; a raw tail is covered at the adopt)
	g_freeze_khash u64
)

// sfprep_drop — a prepared part no adopt took lets go of its memory
fn sfprep_drop(p &SfPrep) {
	if p == unsafe { nil } {
		return
	}
	mut q := unsafe { p }
	for mut s in q.subs {
		if s.wb != unsafe { nil } {
			stdatomic.sub_u64(&g_sfp_bytes, int(s.wb.len))
			sfilt_words_drop(s.wb)
			s.wb = unsafe { nil }
		}
	}
	q.subs = []
	if q.whole != unsafe { nil } {
		mut w := q.whole
		sfilt_words_release(mut w)
		q.whole = unsafe { nil }
	}
}

// sfprep_table — the job's part (off the lock): the entries of the newly
// capped levels `names` (their keys `hss`) as a sub-table naming slots base,
// base + 1, … — the indexes the table gives them if nothing else takes a slot
// first (checked at the adopt)
fn sfprep_table(sf voidptr, base int, names []string, sums []string, hss [][]u64, keep bool) &SfPrep {
	mut total := 0
	for hs in hss {
		total += hs.len
	}
	mut t := &SfpTable{
		subs: [sfp_sub_new(total + total / 16)]
		rng:  0x9e3779b97f4a7c15
		sord: []u64{len: base + names.len}
	}
	// a key two of these levels hold: the newer (higher in the stack) answers
	for k in 0 .. names.len {
		t.sord[base + k] = u64(k + 1)
	}
	for k, hs in hss {
		for h in hs {
			t.add_slot(h, base + k)
		}
	}
	return &SfPrep{
		sf:     sf
		base:   base
		names:  names
		sums:   sums
		counts: hss.map(it.len)
		subs:   t.subs
		hot:    t.hot
		nkeys:  total
		hs:     if keep { hss } else { [][]u64{} }
	}
}

// sfprep_raw_names — the freeze's raw level / raw lineage segment (P26X 2a /
// 2b): the job encodes it, so it is capped first in the job's new stack —
// newly capped like a merge's output, though its name is the freeze's
fn sfprep_raw_names(job &CkptJob) map[string]bool {
	mut out := map[string]bool{}
	for k, l in job.levels {
		if l.raw != unsafe { nil } && k < job.names.len {
			out[job.names[k]] = true
		}
	}
	for k, sg in job.segs {
		if sg.raw != unsafe { nil } && k < job.lnames.len {
			out[job.lnames[k]] = true
		}
	}
	return out
}

// sfprep_refs — the refs part for the job's new stack (off the lock)
fn sfprep_refs(job &CkptJob, nst &ColdStack) &SfPrep {
	idx := nst.capped_idx(job.cap)
	if idx.len == 0 {
		return unsafe { nil }
	}
	if job.rsf == unsafe { nil } {
		// no filter at the freeze: the whole one, as the adopt's first cover builds it
		return &SfPrep{
			whole: sfilt_build(idx.map(nst.levels[it]), idx.map(nst.names[it]))
		}
	}
	if job.rbase < 0 {
		return unsafe { nil }
	}
	mut nn := []string{}
	mut ss := []string{}
	mut hss := [][]u64{}
	rawn := sfprep_raw_names(job)
	for i in idx {
		if nst.names[i] !in job.names || nst.names[i] in rawn {
			nn << nst.names[i]
			ss << nst.sums[i]
			hss << sfilt_refs_hashes(nst.levels[i])
		}
	}
	if nn.len == 0 {
		return unsafe { nil }
	}
	return sfprep_table(job.rsf, job.rbase, nn, ss, hss, job.keep_hs)
}

// sfprep_hs_refs / sfprep_hs_lin — M3: the newly capped levels' / segments'
// key hashes, computed by the job off the lock (the levels sfprep_refs /
// sfprep_lin would prepare); the adopt's cover takes them by name
fn sfprep_hs_refs(job &CkptJob, nst &ColdStack) &SfPrep {
	mut q := &SfPrep{
		hs_only: true
	}
	rawn := sfprep_raw_names(job)
	for i in nst.capped_idx(job.cap) {
		if nst.names[i] !in job.names || nst.names[i] in rawn {
			q.names << nst.names[i]
			q.hs << sfilt_refs_hashes(nst.levels[i])
		}
	}
	if q.names.len == 0 {
		return unsafe { nil }
	}
	return q
}

fn sfprep_hs_lin(job &CkptJob, segs []&LinCold, names []string) &SfPrep {
	mut q := &SfPrep{
		hs_only: true
	}
	rawn := sfprep_raw_names(job)
	for i, sg in segs {
		if job.cap > 0 && 2 * sg.nacts >= job.cap && sg.v3 && (names[i] !in job.lnames
			|| names[i] in rawn) {
			q.names << names[i]
			q.hs << sfilt_lin_hashes(sg)
		}
	}
	if q.names.len == 0 {
		return unsafe { nil }
	}
	return q
}

// sfprep_hs_of — the job's hashes of level `name` (M3), none when it has none
fn sfprep_hs_of(p &SfPrep, name string) ?[]u64 {
	if p == unsafe { nil } || !p.hs_only {
		return none
	}
	for k, nm in p.names {
		if nm == name {
			return p.hs[k]
		}
	}
	return none
}

// sfprep_lin — the lineage part for the job's segments (off the lock)
fn sfprep_lin(job &CkptJob, segs []&LinCold, names []string, sums []string) &SfPrep {
	mut idx := []int{}
	for i, sg in segs {
		if job.cap > 0 && 2 * sg.nacts >= job.cap && sg.v3 {
			idx << i
		}
	}
	if idx.len == 0 {
		return unsafe { nil }
	}
	if job.lsf == unsafe { nil } {
		return &SfPrep{
			whole: sfilt_build_lin(idx.map(segs[it]), idx.map(names[it]))
		}
	}
	if job.lbase < 0 {
		return unsafe { nil }
	}
	mut nn := []string{}
	mut ss := []string{}
	mut hss := [][]u64{}
	rawn := sfprep_raw_names(job)
	for i in idx {
		if names[i] !in job.lnames || names[i] in rawn {
			nn << names[i]
			ss << sums[i]
			hss << sfilt_lin_hashes(segs[i])
		}
	}
	if nn.len == 0 {
		return unsafe { nil }
	}
	return sfprep_table(job.lsf, job.lbase, nn, ss, hss, job.keep_hs)
}

// sfprep_fb — `n` prepared levels fall back to the cover (kind 0 refs, 4
// lineage; why 1 a doubling took over, 2 the slot moved / the table broke,
// 3 other)
fn sfprep_fb(kind int, why int, n int) {
	g_sfprep[kind + why] += u64(n)
	g_sfa[15] += u64(n)
}

// sfprep_whole — the stack has no filter yet: take the one the job built
// when it covers exactly the capped levels `want`; false: build as today
fn sfprep_whole(p &SfPrep, want []string, kind int) &StackFilter {
	if p == unsafe { nil } || p.whole == unsafe { nil } {
		return unsafe { nil }
	}
	mut q := unsafe { p }
	if q.whole.covered != want {
		sfprep_fb(kind, 3, q.whole.covered.len)
		return unsafe { nil }
	}
	w := q.whole
	q.whole = unsafe { nil }
	g_sfprep[kind] += u64(want.len)
	g_sfa[14] += u64(want.len)
	return w
}

// sfprep_attach — under the adopt's lock, O(levels + sub-tables): the job's
// sub-table joins filter `f` when `f` is the filter the freeze saw (no
// doubling took over: `took`), its table's next slot is the job's base and
// none of the levels is covered yet; else the levels are left to the cover
// (counted). `names` is the new stack's level names.
fn sfprep_attach(mut f StackFilter, names []string, p &SfPrep, took bool, kind int) {
	if p == unsafe { nil } {
		return
	}
	mut q := unsafe { p }
	if q.hs_only {
		return // the cover places them (sfprep_hs_of)
	}
	if q.whole != unsafe { nil } {
		// a filter came since the freeze (the stack had none then)
		sfprep_fb(kind, 3, q.whole.covered.len)
		return
	}
	if q.names.len == 0 {
		return
	}
	if took || voidptr(f) != q.sf {
		sfprep_fb(kind, 1, q.names.len)
		return
	}
	mut pt := f.pt
	if pt == unsafe { nil } || pt.broken || pt.sname.len != q.base
		|| q.base + q.names.len > sfp_max_slots {
		sfprep_fb(kind, 2, q.names.len)
		return
	}
	mut at := []int{cap: q.names.len}
	for nm in q.names {
		i := names.index(nm)
		if i < 0 || nm in f.cov || nm in pt.slot_of {
			sfprep_fb(kind, 3, q.names.len)
			return
		}
		at << i
	}
	for k, nm in q.names {
		sfp_next_order(mut f, names, at[k])
		f.begin(nm)
		pt.scount[q.base + k] = q.counts[k]
		f.mark(nm)
	}
	pt.nkeys += q.nkeys
	f.nkeys += q.nkeys
	// before the sub-table the table's adds go to (its last), which stays last
	mut subs := []&SfpSub{cap: pt.subs.len + q.subs.len}
	subs << pt.subs[..pt.subs.len - 1]
	subs << q.subs
	subs << pt.subs[pt.subs.len - 1]
	pt.subs = subs
	q.subs = []
	for h, sl in q.hot {
		if old := pt.hot[h] {
			if pt.sord[sl] > pt.sord[old] {
				pt.hot[h] = sl
			}
		} else {
			pt.hot[h] = sl
		}
	}
	if f.kdir != '' && q.hs.len == q.names.len {
		for k, nm in q.names {
			sfilt_keys_write_bg(f.kdir, f.kpre, nm, q.sums[k], q.hs[k])
		}
	}
	g_sfprep[kind] += u64(q.names.len)
	g_sfa[14] += u64(q.names.len)
}

// sfprep_at — at the freeze (under the lock): the filter a job's part is
// built against and its table's next slot index (-1: not the precise table,
// or a broken one: no part)
fn sfprep_at(f &StackFilter) (voidptr, int) {
	if f == unsafe { nil } {
		return unsafe { nil }, 0
	}
	if f.pt == unsafe { nil } || f.pt.broken {
		return voidptr(f), -1
	}
	return voidptr(f), f.pt.sname.len
}
