@[has_globals]
module store

import time
import sync.stdatomic

// store_s2_census.v — cx-private#2037 DESIGN rev 5 slice S2 step 1 (read, counters
// only; pp2037-p2xa): which in-memory structure holds the live set that grows by
// ~580 B a W2 append (gctrace marked 11 -> 290 MB in 60 s). Behind
// CX_FABRIC_TRACE=1 only: one `[fab-trace side=store step=s2-census …]` line per
// sample — every 5 s from a journal append (the journal's per-stream maps and the
// store's maps, both under their locks) and at each refs checkpoint freeze /
// adopt (the store's maps). Each field is `name=<entries>/<payload bytes>`:
// payload = key + value bytes (string / []u8 lengths; 8 for an i64 / bool /
// pointer value), never the map's own slots. No behaviour change.

__global g_s2_census_t0 = i64(0)
__global g_s2_census_next = i64(0)

const s2_census_period_ns = i64(5) * 1000000000

fn s2_ms_now() i64 {
	now := time.sys_mono_now()
	if g_s2_census_t0 == 0 {
		g_s2_census_t0 = i64(now)
	}
	return (i64(now) - g_s2_census_t0) / 1000000
}

fn s2_mss(m map[string]string) string {
	mut b := i64(0)
	for k, v in m {
		b += k.len + v.len
	}
	return '${m.len}/${b}'
}

fn s2_msb(m map[string]bool) string {
	mut b := i64(0)
	for k, _ in m {
		b += k.len + 1
	}
	return '${m.len}/${b}'
}

fn s2_msi(m map[string]i64) string {
	mut b := i64(0)
	for k, _ in m {
		b += k.len + 8
	}
	return '${m.len}/${b}'
}

fn s2_msu(m map[string][]u8) string {
	mut b := i64(0)
	for k, v in m {
		b += k.len + v.len
	}
	return '${m.len}/${b}'
}

fn s2_ls(a []string) string {
	mut b := i64(0)
	for s in a {
		b += s.len
	}
	return '${a.len}/${b}'
}

fn s2_adv(a []StoreAdvance) string {
	mut b := i64(0)
	for x in a {
		b += x.plane.len + x.kind.len + x.name.len + x.hash.len + x.root.len + 8
	}
	return '${a.len}/${b}'
}

fn s2_gc() string {
	u := gc_heap_usage()
	return 'gc-heap=${u.heap_size} gc-free=${u.free_bytes} gc-use=${gc_memory_use()} gc-cycles=${gc_cycles()}'
}

// s2_store_fields — the store's per-key collections. Under the op-lock.
fn s2_store_fields(ms &MemStore) string {
	mut cold := 'cold-levels=0'
	if ms.cold != unsafe { nil } {
		mut sw := 0
		if ms.cold.sfilt != unsafe { nil } {
			sw = ms.cold.sfilt.words.len
		}
		cold = 'cold-levels=${ms.cold.levels.len} cold-pos=${ms.cold.pos.len} cold-sfilt-words=${sw}'
	}
	mut lin := 'lin-segs=0'
	if ms.lin_cold != unsafe { nil } {
		lin = 'lin-segs=${ms.lin_cold.segs.len}'
	}
	mut memo := 'cold-memo=0/0'
	if ms.cold_memo != unsafe { nil } {
		memo = 'cold-memo=${ms.cold_memo.alias.len + ms.cold_memo.docs.len}/0'
	}
	mut lmemo := 'lin-memo=0'
	if ms.lin_memo != unsafe { nil } {
		lmemo = 'lin-memo=${ms.lin_memo.heads.len}'
	}
	return 'docs=${s2_mss(ms.docs)} doc_order=${s2_ls(ms.doc_order)} blob_kind=${s2_msb(ms.blob_kind)} aliases=${s2_mss(ms.aliases)} alias_order=${s2_ls(ms.alias_order)} cold_dead=${s2_msb(ms.cold_dead)} cold_dead_dirty=${s2_ls(ms.cold_dead_dirty)} cold_alias_dead=${s2_msb(ms.cold_alias_dead)} cold_alias_dead_dirty=${s2_ls(ms.cold_alias_dead_dirty)} alias_dirty=${s2_ls(ms.alias_dirty)} doc_over_dirty=${s2_ls(ms.doc_over_dirty)} doc_removed=${s2_ls(ms.doc_removed)} alias_removed=${s2_ls(ms.alias_removed)} held_recs=${s2_ls(ms.held_recs)} obj_roots=${s2_msu(ms.obj_roots)} advances=${s2_adv(ms.advances)} adv_pos=${s2_msi(ms.adv_pos)} adv_floor=${s2_msi(ms.adv_floor)} adv_refs=${s2_msb(ms.adv_refs)} lineage_pend=${s2_ls(ms.lineage_pend)} lineage_tail=${s2_ls(ms.lineage_tail)} erased=${s2_mss(ms.erased)} erased_order=${s2_ls(ms.erased_order)} erased_roots=${s2_mss(ms.erased_roots)} names_lazy=${s2_mss(ms.names_lazy)} names_lazy_known=${s2_mss(ms.names_lazy_known)} obj_cache=${s2_msu(ms.obj_cache)} fresh=${ms.fresh.len} doc_manifested=${s2_msb(ms.doc_manifested)} alias_manifested=${s2_mss(ms.alias_manifested)} tc_digest=${s2_mss(ms.tc_digest)} tc_mem=${s2_msu(ms.tc_mem)} ${memo} ${lmemo} ${cold} ${lin} refs_delta=${ms.refs_delta} log_records=${ms.log_records}'
}

// s2_store_census — one line at a refs checkpoint's freeze / adopt. Under the op-lock.
fn s2_store_census(ms &MemStore, tag string) {
	if !fab_trace_on() {
		return
	}
	t := s2_ms_now()
	eprintln('[fab-trace side=store step=s2-census tag=${tag} t-ms=${t} ${s2_store_fields(ms)} ${s2_gc()}]')
}

// s2_journal_census — every 5 s from a journal append, under the store's op-lock:
// the journal's per-stream maps (under its smu, as jrn_named_put writes them) and
// the store's maps.
fn s2_journal_census(ms &MemStore, j &Journal) {
	t := s2_ms_now()
	if t * 1000000 < g_s2_census_next {
		return
	}
	g_s2_census_next = t * 1000000 + s2_census_period_ns
	mut named := 0
	mut nkey := i64(0)
	mut nstr := i64(0)
	mut necache := 0
	mut necb := i64(0)
	mut seen := ''
	mut pend := 0
	if j.jmu != unsafe { nil } {
		mut mu := j.jmu.smu
		mu.@lock()
		named = j.named.len
		for k, st in j.named {
			nkey += k.len
			nstr += st.head_hash.len + st.seam_anchor.len
			if st.ecache != unsafe { nil } {
				necache++
				necb += jrn_ecache_bytes(st.ecache)
			}
		}
		seen = s2_mss(j.head_seen)
		pend = j.pend.len
		mu.unlock()
	}
	eprintln('[fab-trace side=store step=s2-census tag=tick t-ms=${t} named=${named}/${nkey + nstr} named-ecache=${necache}/${necb} head_seen=${seen} named-loads=${stdatomic.load_u64(&g_jrn_named_loads)} named-drops=${stdatomic.load_u64(&g_jrn_named_drops)} pend=${pend} subs=${j.subs.len} ${s2_store_fields(ms)} ${s2_gc()}]')
}
