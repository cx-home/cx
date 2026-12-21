module store

// cx-private#2037 P26X (design-private2037x 09:45; CX_2037_PREANS): an
// append's two puts ask under the store lock whether the store holds the
// document already, and a hot-map miss walks the refs cold stack's levels
// (ms.cold.doc_has: W2 4.19 us of the hold's 6.4 us has-root an append). With
// the switch on the speculation reads that answer before the take, on a stack
// registered for a read off the lock, and the hold takes it while the stack is
// still the store's. Counted (an append's stepped hold): the puts' stack
// doc_has walks under the lock > 0 off -> 0 on; the answers identical on/off
// (the puts the store held already, every stream's head after a reopen); and
// an answer read on a stack a checkpoint has replaced since is not taken: the
// hold walks the new stack (counted stale), so a document deleted and
// checkpointed away in between is put again.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn pa_append(j cx.Node, stream string, i int) string {
	// the payload repeats across streams (a stack hit after the reopen); the
	// entry is new (a stack miss)
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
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

fn pa_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn pa_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn pa_heads(j cx.Node, ks []int) []string {
	mut out := []string{}
	for k in ks {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		out << render_canonical(h)
	}
	return out
}

struct PaSide {
mut:
	walks  u64 // the puts' stack doc_has walks under the lock
	puts   u64
	dups   u64 // the puts whose document the store held already
	heads  []string
	heads2 []string // after a reopen
	stale  u64
}

// pa_side — 300 streams past the checkpoint floor, closed and reopened (their
// documents in the refs cold stack); then 2 rounds of appends on 120 streams,
// counted; then a reopen and the heads read again
fn pa_side(on bool) PaSide {
	root := os.join_path(os.temp_dir(), 'cx_preans_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	g_2037_apphold = 1
	g_2037_preans = if on { 1 } else { 2 }
	n := 300
	j := pa_open(root)
	mut ms0 := pa_store(j)
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		assert pa_append(j, 'agg-${k}', 0) == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := pa_open(root)
	ms := pa_store(j2)
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 1, 'the reopened store maps no cold stack'
	was := g_wl_stat
	g_wl_stat = true
	ap_reset()
	ks := []int{len: 120, init: index * 2}
	for r in 1 .. 3 {
		for k in ks {
			// round 1's payload [put i="0"] was put by every stream before the reopen
			assert pa_append(j2, 'agg-${k}', r - 1) == ''
		}
	}
	g_wl_stat = was
	mut out := PaSide{
		walks: g_pa_stack_ul
		stale: g_pa_stale
		puts:  g_ap_put_n
		dups:  g_ap_put_dup
		heads: pa_heads(j2, ks)
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j3 := pa_open(root)
	out.heads2 = pa_heads(j3, ks)
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_onetake = 0
	g_2037_ulmemo = 0
	g_2037_apphold = 0
	g_2037_preans = 0
	return out
}

fn test_preans_puts_walk_no_cold_stack_under_the_lock_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	off := pa_side(false)
	on := pa_side(true)
	println('PREANS has-root stack walks under the lock: off ${off.walks} of ${off.puts} puts (dups ${off.dups}) | on ${on.walks} of ${on.puts} puts (dups ${on.dups}, stale ${on.stale})')
	assert off.puts > 0 && off.walks > 0, 'off: the puts walk no cold stack (the count reads nothing): walks ${off.walks} puts ${off.puts}'
	assert on.puts == off.puts && on.dups == off.dups, 'the puts / held answers differ on/off: on ${on.puts}/${on.dups} off ${off.puts}/${off.dups}'
	assert on.heads == off.heads, 'the heads differ on/off'
	assert on.heads2 == off.heads2 && on.heads2 == on.heads, 'the heads after a reopen differ'
	assert on.walks == 0, 'switch on: the puts walk the cold stack ${on.walks} times under the lock'
}

// a ColdKnown read on a stack a checkpoint has replaced since is not taken:
// the hold walks the store's stack (counted stale) — a document present on the
// old stack, deleted and checkpointed away, is put again
fn test_preans_stale_stack_answer_is_read_again_2037() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_preans_stale_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	mut keys := []string{}
	for i in 0 .. 30 {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc s=${i}]')]) or {
			panic('put')
		}
		keys << cx.scalar_value_str_public(r.scalar_node().value)
	}
	store_lock_enter(mut ms)
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	store_lock_exit(mut ms)
	x := keys[7]
	assert ms.cold != unsafe { nil } && x !in ms.obj_roots && ms.cold.doc_has(x), 'the doc is not on the cold stack'
	// the answer read ahead on this stack
	k := ColdKnown{
		st:  voidptr(ms.cold)
		hit: ms.cold.doc_has(x)
	}
	store_stdlib_builtin_inner('store-delete-doc', [h, store_str(x)]) or { panic('delete') }
	store_lock_enter(mut ms)
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	store_lock_exit(mut ms)
	assert voidptr(ms.cold) != k.st, 'the checkpoint did not replace the stack'
	assert !store_has_root(ms, x), 'the deleted doc still reads present'
	node := (cx.parse('[doc s=7]') or { panic('parse') }).elements[0]
	prep := store_put_prep(ms, 'store-put-doc', [h, node])
	assert prep.ok && prep.hash == x, 'the prep names another doc: ${prep.hash} vs ${x}'
	pa_reset()
	was := g_wl_stat
	g_wl_stat = true
	ms.ap_take = 3
	put := store_put_canonical_doc_g(mut ms, prep.hash, prep.canonical, prep.parsed,
		prep.elems, prep.full, k, unsafe { nil }, false) or { panic('put: ${err.msg()}') }
	ms.ap_take = 0
	g_wl_stat = was
	println('PREANS stale: put ${put} stale ${g_pa_stale} walks ${g_pa_stack_ul}')
	assert put, 'a stale read-ahead answer (present on the replaced stack) kept the doc out'
	assert g_pa_stale == 1 && g_pa_stack_ul == 1, 'the stale answer was not counted and read again: stale ${g_pa_stale} walks ${g_pa_stack_ul}'
	assert store_has_root(ms, x), 'the doc put again does not read present'
	store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
