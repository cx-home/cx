@[has_globals]
module store

import sync.stdatomic

// P25X step 1 READ (cx-private#2037, pp2037-p25xa): the stored-table reads
// (bucket preads of a stored cuckoo sub-table, window preads of the stored
// wide overflow) by caller — the table (refs / lineage), the sub-table (base
// / overflow), the append's phase (other / first touch / speculation /
// commit) — and whether the thread held the store's op-lock. Counted only
// while CX_COLD_STATS (g_sfp_count) is on; printed on the cold-stats line.
@[thread_local]
__global (
	g_sfr_tab    int // the table the thread's next plan reads: 0 refs, 1 lineage
	g_sfr_phase  int // 0 other, 1 first touch, 2 speculation, 3 commit
	g_sfr_locked int // the thread's takes of a store op-lock (enter +1, exit -1)
)

__global (
	g_sfr_reads [32]u64 // [tab][sub][phase][locked]
	g_sfr_plans [16]u64 // [tab][phase][locked]: plans that read a stored sub-table
)

@[inline]
fn sfr_lk() int {
	return if g_sfr_locked > 0 { 1 } else { 0 }
}

@[inline]
fn sfr_note_read(sub int) {
	if !g_sfp_count {
		return
	}
	i := ((g_sfr_tab & 1) << 4) | ((sub & 1) << 3) | ((g_sfr_phase & 3) << 1) | sfr_lk()
	stdatomic.add_u64(&g_sfr_reads[i], 1)
}

@[inline]
fn sfr_note_plan() {
	if !g_sfp_count {
		return
	}
	i := ((g_sfr_tab & 1) << 3) | ((g_sfr_phase & 3) << 1) | sfr_lk()
	stdatomic.add_u64(&g_sfr_plans[i], 1)
}

// sfr_reset — a test's zero
fn sfr_reset() {
	for i in 0 .. 32 {
		stdatomic.store_u64(&g_sfr_reads[i], 0)
	}
	for i in 0 .. 16 {
		stdatomic.store_u64(&g_sfr_plans[i], 0)
	}
}

// sfr_under — stored-table reads made with an op-lock held
fn sfr_under() u64 {
	mut n := u64(0)
	for i in 0 .. 32 {
		if i & 1 == 1 {
			n += stdatomic.load_u64(&g_sfr_reads[i])
		}
	}
	return n
}

fn sfr_total() u64 {
	mut n := u64(0)
	for i in 0 .. 32 {
		n += stdatomic.load_u64(&g_sfr_reads[i])
	}
	return n
}

fn sfr_plans_total() u64 {
	mut n := u64(0)
	for i in 0 .. 16 {
		n += stdatomic.load_u64(&g_sfr_plans[i])
	}
	return n
}

const sfr_tabs = ['ref', 'lin']
const sfr_subs = ['base', 'ovf']
const sfr_phases = ['oth', 'ft', 'spec', 'commit']

// sfr_line — the nonzero counts: sfr=<tab>.<sub>.<phase>.<L|U>:<n>,... and
// sfr-plans=<tab>.<phase>.<L|U>:<n>,...
fn sfr_line() string {
	mut a := []string{}
	for i in 0 .. 32 {
		n := stdatomic.load_u64(&g_sfr_reads[i])
		if n > 0 {
			a << '${sfr_tabs[i >> 4]}.${sfr_subs[(i >> 3) & 1]}.${sfr_phases[(i >> 1) & 3]}.${if i & 1 == 1 {
				'L'
			} else {
				'U'
			}}:${n}'
		}
	}
	mut b := []string{}
	for i in 0 .. 16 {
		n := stdatomic.load_u64(&g_sfr_plans[i])
		if n > 0 {
			b << '${sfr_tabs[i >> 3]}.${sfr_phases[(i >> 1) & 3]}.${if i & 1 == 1 {
				'L'
			} else {
				'U'
			}}:${n}'
		}
	}
	return 'sfr=${a.join(',')} sfr-plans=${b.join(',')} sfr-under=${sfr_under()} sfm-hits=${stdatomic.load_u64(&g_sfm_hits)}'
}

// sfr_sub_reads — stored-table reads of sub-table kind `sub` (0 base, 1 overflow)
fn sfr_sub_reads(sub int) u64 {
	mut n := u64(0)
	for i in 0 .. 32 {
		if (i >> 3) & 1 == sub {
			n += stdatomic.load_u64(&g_sfr_reads[i])
		}
	}
	return n
}
