@[has_globals]
module store

// cx-private#2037 P26X (design-private2037x 09:45; CX_2037_PREANS; default on since the landing defaults, =0 off):
// an append's two puts ask the store whether it holds the document already
// (store_has_root_k: the hot map, the removal set, then the refs cold stack's
// doc_has). On W2 the stack's doc_has is 4.19 us of the hold's 6.4 us has-root
// an append (179k of 223k hot-map misses walk the stack's levels). A stack is
// never changed, only replaced (a checkpoint adopt swaps ms.cold), so its
// answer is read by the speculation on a stack registered for a read off the
// lock (cold_pre_refs) and carried in the put's PutPre as a ColdKnown{st, hit};
// the hold asks the hot map and the removal set as before and takes the stack's
// answer only while `st` is still ms.cold (store_cold_known_on), else it walks
// the stack itself (a stale answer, counted).
import os
import sync.stdatomic

__global (
	// CX_2037_PREANS: 0 = read the env, 1 on, 2 off (tests set it)
	g_2037_preans int
	// counted in an append's stepped hold (g_wl_stat): the puts' cold-stack
	// doc_has walks under the store lock, and the read-ahead answers found
	// stale there (their stack replaced since)
	g_pa_stack_ul u64
	g_pa_stale    u64
	// a first touch's held_guesses: the held packs' filters asked under the
	// take, guesses made off the lock and taken / not taken (G or root moved),
	// first touches that asked the packs, and those the warm read found nothing for
	g_pa_hg_ul     u64
	g_pa_hg_taken  u64
	g_pa_hg_stale  u64
	g_pa_hg_calls  u64
	g_pa_hg_miss   u64
)

fn preans_on() bool {
	if g_2037_preans == 0 {
		g_2037_preans = if os.getenv('CX_2037_PREANS') != '0' { 1 } else { 2 }
	}
	return g_2037_preans == 1
}

// pa_count_has_root — under the lock, in an append's stepped hold: whether the
// put's has-root will walk the refs stack (no hot / dead / read-ahead / memo
// answer), and whether a read-ahead answer it carries is stale
fn pa_count_has_root(ms &MemStore, key string, k ColdKnown) {
	if key in ms.obj_roots || ms.cold == unsafe { nil } || key in ms.cold_dead {
		return
	}
	if store_cold_known_on(k, voidptr(ms.cold)) {
		return
	}
	if k.st != unsafe { nil } {
		stdatomic.add_u64(&g_pa_stale, 1)
	}
	if store_cold_memo_on(ms) && (key in ms.cold_memo.docs || key in ms.cold_memo.nodoc) {
		return
	}
	stdatomic.add_u64(&g_pa_stack_ul, 1)
}

// pa_read_ahead — with no lock held: the refs cold stack's doc_has of the two
// documents of an append, on the stack registered for the read (cold_pre_refs)
// — zero ColdKnowns when the store has none to read (or a close is under way)
fn pa_read_ahead(ms &MemStore, a string, b string) (ColdKnown, ColdKnown) {
	mut cp := ColdPre{}
	if !cold_pre_refs(ms, mut cp) {
		return ColdKnown{}, ColdKnown{}
	}
	st := cp.st
	ka := if a != '' { ColdKnown{
		st:  voidptr(st)
		hit: st.doc_has(a)
	} } else { ColdKnown{} }
	kb := if b != '' { ColdKnown{
		st:  voidptr(st)
		hit: st.doc_has(b)
	} } else { ColdKnown{} }
	cold_free_read_exit()
	return ka, kb
}

fn pa_reset() {
	stdatomic.store_u64(&g_pa_stack_ul, 0)
	stdatomic.store_u64(&g_pa_stale, 0)
	for c in [&g_pa_hg_ul, &g_pa_hg_taken, &g_pa_hg_stale, &g_pa_hg_calls, &g_pa_hg_miss] {
		stdatomic.store_u64(c, 0)
	}
}

fn pa_steps_part() string {
	return ' pa-stack-ul=${stdatomic.load_u64(&g_pa_stack_ul)} pa-stale=${stdatomic.load_u64(&g_pa_stale)} pa-hg-ul-asked=${stdatomic.load_u64(&g_pa_hg_ul)} pa-hg-taken=${stdatomic.load_u64(&g_pa_hg_taken)} pa-hg-stale=${stdatomic.load_u64(&g_pa_hg_stale)} pa-hg-calls=${stdatomic.load_u64(&g_pa_hg_calls)} pa-hg-warm-miss=${stdatomic.load_u64(&g_pa_hg_miss)} preans=${if preans_on() { 1 } else { 0 }}'
}
