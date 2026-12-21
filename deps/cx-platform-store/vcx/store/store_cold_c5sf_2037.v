@[has_globals]
module store

import os
import sync.stdatomic

// store_cold_c5sf_2037.v — cx-private#2037 LEVERS P16X (design-private2037o's
// 16:02 ruling on C5), switch CX_2037_C5SF (off unless =1): alias_maybe asks
// the stack filter before any level's own filter.
//
// READ (pp2037-p16xa, READ 3 all4 profile): 93 of the 100 cache fetches an
// append were ColdStack.alias_maybe — a stream's first touch asks whether any
// level may hold its head alias (stdlib_journal.v jrn_first_touch_warm) by
// probing EVERY level's own alias filter, never the stack filter; with P8X the
// covered levels' filters are unpinned at the open, so each probe read the
// filter's bit-count word and its 64-byte block through the block cache (two
// blocks a level). alias_lookup on the same stack asks the stack filter first;
// with C5SF alias_maybe does the same: a covered level the precise plan (or
// the Bloom stack filter) rules out is skipped, a covered level the precise
// plan names answers maybe without its own filter, and only the levels above
// the cover probe theirs (pinned, C1).

__global (
	g_2037_c5sf       u64 // 0 = not read yet, 1 = on, 2 = off
	g_amaybe_calls    u64 // alias_maybe calls (counted with CX_COLD_STATS)
	g_amaybe_probes   u64 // level filters alias_maybe probed (counted)
)

// cold_c5sf_on — CX_2037_C5SF (default off; =1 on), read once.
@[inline]
fn cold_c5sf_on() bool {
	mut s := stdatomic.load_u64(&g_2037_c5sf)
	if s == 0 {
		s = if os.getenv('CX_2037_C5SF') == '1' { u64(1) } else { u64(2) }
		stdatomic.store_u64(&g_2037_c5sf, s)
	}
	return s == 1
}

// cold_c5sf_set sets the switch (tests); answers the old setting.
fn cold_c5sf_set(on bool) bool {
	old := cold_c5sf_on()
	stdatomic.store_u64(&g_2037_c5sf, if on { u64(1) } else { u64(2) })
	return old
}

// amaybe_counts — (calls, level filter probes) of alias_maybe so far
fn amaybe_counts() (u64, u64) {
	return stdatomic.load_u64(&g_amaybe_calls), stdatomic.load_u64(&g_amaybe_probes)
}

// alias_maybe_sf — alias_maybe through the stack filter (C5SF): false only
// when the stack filter rules `name` out of every covered level and every
// level above the cover rules it out by its own filter
fn (s &ColdStack) alias_maybe_sf(name string, h u64) bool {
	use := s.sfilt != unsafe { nil } && !s.sfilt_off
	prec := use && s.sfilt.pt != unsafe { nil }
	mut asked := false
	mut out := false
	mut plan := PrecPlan{}
	for i := s.levels.len - 1; i >= 0; i-- {
		capped := use && i < s.cov.len && s.cov[i]
		if capped {
			if !asked {
				asked = true
				if prec {
					plan = s.sfp_plan_of(h)
				} else {
					out = s.sfilt_out(h)
				}
			}
			if out || (prec && !plan.reads(i)) {
				continue
			}
			if prec && !plan.all {
				// the precise table names this level: it may hold the name
				return true
			}
		}
		l := s.levels[i]
		if g_kidx_count {
			stdatomic.add_u64(&g_amaybe_probes, 1)
		}
		if l.filter_has(l.afo, h) {
			return true
		}
	}
	return false
}
