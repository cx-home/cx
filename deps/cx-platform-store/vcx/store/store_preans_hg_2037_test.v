module store

// cx-private#2037 P26X (2) (design-private2037x 09:45; CX_2037_PREANS): a
// journal first touch asks every held pack's membership filter for the
// stream head's object under the store lock (held_guesses: W2 48.4 packs
// walked a call, 5.5 us an append). The guesses are hints (warm_pack_object
// reads and verifies after the lock), and the head's root is known before the
// take whenever the first touch's cold read-ahead answered — so with the switch
// on they are made before the take, on the pack set of generation G, and the
// take only checks the root and G. Counted (stepped first touches after a
// reopen, the heads in the refs cold stack, their objects in sealed packs):
// held packs' filters asked under the take > 0 off -> 0 on; the first touches
// whose warm read found nothing not up; every stream continues its chain
// identically on/off.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn ph_append(j cx.Node, stream string, i int) string {
	ev := (cx.parse('[put s="${stream}" i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn ph_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn ph_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn ph_heads(j cx.Node, ks []int) []string {
	mut out := []string{}
	for k in ks {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		out << render_canonical(h)
	}
	return out
}

struct PhSide {
mut:
	asked  u64 // held packs' filters asked under the first-touch take
	calls  u64 // first touches that asked the packs
	miss   u64 // ... whose warm read found nothing
	taken  u64
	stale  u64
	packs  int
	heads  []string
	heads2 []string
}

// ph_side — 400 streams, small packs, past the checkpoint floor; closed and
// reopened; then the first touches of 40 streams, counted; then a reopen
fn ph_side(on bool) PhSide {
	root := os.join_path(os.temp_dir(), 'cx_preans_hg_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	g_2037_apphold = 1
	g_2037_preans = if on { 1 } else { 2 }
	n := 400
	j := ph_open(root)
	mut ms0 := ph_store(j)
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		assert ph_append(j, 'agg-${k}', 0) == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := ph_open(root)
	ms := ph_store(j2)
	assert ms.cold != unsafe { nil }, 'the reopened store maps no cold stack'
	packs := ms.obj_pack.pack_count()
	assert packs >= 1, 'the reopened store holds no pack'
	// warm-up: other streams' first touches
	for k in 300 .. 316 {
		assert ph_append(j2, 'agg-${k}', 1) == ''
	}
	was := g_wl_stat
	g_wl_stat = true
	ap_reset()
	ks := []int{len: 40, init: 3 + 7 * index}
	for k in ks {
		assert ph_append(j2, 'agg-${k}', 1) == ''
	}
	g_wl_stat = was
	mut out := PhSide{
		asked: g_pa_hg_ul
		calls: g_pa_hg_calls
		miss:  g_pa_hg_miss
		taken: g_pa_hg_taken
		stale: g_pa_hg_stale
		packs: packs
		heads: ph_heads(j2, ks)
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j3 := ph_open(root)
	out.heads2 = ph_heads(j3, ks)
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_onetake = 0
	g_2037_ulmemo = 0
	g_2037_apphold = 0
	g_2037_preans = 0
	return out
}

fn test_preans_first_touch_asks_no_pack_filter_under_the_lock_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	off := ph_side(false)
	on := ph_side(true)
	println('PREANS held-guesses under the take: off ${off.asked} filters asked in ${off.calls} first touches (warm misses ${off.miss}) | on ${on.asked} in ${on.calls} (warm misses ${on.miss}, taken ${on.taken}, stale ${on.stale}); packs off ${off.packs} on ${on.packs}')
	assert off.calls > 0 && off.asked > 0, 'off: no first touch asked the packs (the count reads nothing): ${off.calls} / ${off.asked}'
	assert on.calls == off.calls, 'the first touches that asked the packs differ on/off: ${on.calls} vs ${off.calls}'
	assert on.miss <= off.miss, 'switch on: the warm read found nothing ${on.miss} times (off ${off.miss})'
	assert on.heads == off.heads, 'the heads differ on/off'
	assert on.heads2 == on.heads && off.heads2 == off.heads, 'the heads after a reopen differ'
	for h in on.heads {
		assert h.contains('seq="2"') || h.contains('seq=2'), 'a head not at seq 2: ${h}'
	}
	assert on.asked == 0, 'switch on: ${on.asked} held packs filters asked under the first-touch take'
}
