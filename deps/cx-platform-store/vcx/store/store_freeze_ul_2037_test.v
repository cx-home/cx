module store

// cx-private#2037 piece P26X step 2 (design-private2037w 05:00; switch
// CX_2037_LEADIO=1): the checkpoint FREEZE under the store lock keeps only
// the snapshot — the hot refs level and the lineage tail (with its floor
// records) are encoded by the background job, off the lock. Counted:
// g_freeze_encodes — the encodes a freeze made while it held the lock (red:
// one refs level each freeze, one lineage tail each freeze with acts); with
// the switch on 0, and every doc, alias and lineage act reads back after the
// joins and after a reopen, as with the switch off.
import code { caps_set_all }
import cx
import os

fn fz_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn fz_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn fz_put(h cx.Node, text string) string {
	r := fz_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

struct FzRun {
	freezes  u64
	encodes  u64
	lin_enc  u64
	acts     int
	roots    int
	aliases  int
	reacts   int
	reroots  int
	realiases int
	same     bool
}

// fz_run — 60 docs put one by one (an alias every 5th, a delete every 7th)
// on a background-checkpointing store (refs floor 12), the jobs joined;
// then a reopen
//
// cx-private#2037 L2 (landing defaults): `raw` — the freeze hands the hot
// refs and the lineage tail over raw (CX_2037_REFSRAW=1 CX_2037_LINRAW=1),
// the freeze these reds were written over; the landing env runs them =0 (the
// freeze encodes in memory under its lock, the job writes), now the default
fn fz_run(tag string, on bool) FzRun {
	return fz_run_raw(tag, on, true)
}

fn fz_run_raw(tag string, on bool, raw bool) FzRun {
	caps_set_all()
	prev := [os.getenv('CX_2037_LEADIO'), os.getenv('CX_2037_REFSRAW'),
		os.getenv('CX_2037_LINRAW')]
	os.setenv('CX_2037_LEADIO', if on { '1' } else { '0' }, true)
	os.setenv('CX_2037_REFSRAW', if raw { '1' } else { '0' }, true)
	os.setenv('CX_2037_LINRAW', if raw { '1' } else { '0' }, true)
	defer {
		os.setenv('CX_2037_LEADIO', prev[0], true)
		os.setenv('CX_2037_REFSRAW', prev[1], true)
		os.setenv('CX_2037_LINRAW', prev[2], true)
	}
	dir := os.join_path(os.temp_dir(), 'cx_freeze_ul_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := fz_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	f0 := g_freeze_n
	e0 := g_freeze_encodes
	l0 := g_freeze_lin_encodes
	mut docs := []string{}
	for i in 0 .. 60 {
		docs << fz_put(h, '[doc n=${i}]')
		if i % 5 == 4 {
			fz_call('store-set-alias', [h, store_str('a${i}'), store_str(docs[i])])
		}
		if i % 7 == 6 {
			fz_call('store-delete-doc', [h, store_str(docs[i - 3])])
		}
	}
	store_ckpt_join(mut ms)
	acts := store_adv_len(ms)
	roots := store_root_count(ms)
	aliases := store_alias_count(ms)
	text := fz_state(ms)
	r0 := FzRun{
		freezes: g_freeze_n - f0
		encodes: g_freeze_encodes - e0
		lin_enc: g_freeze_lin_encodes - l0
		acts:    acts
		roots:   roots
		aliases: aliases
	}
	fz_call('store-close', [h])
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms2 := fz_ms(h2)
	r := FzRun{
		...r0
		reacts:    store_adv_len(ms2)
		reroots:   store_root_count(ms2)
		realiases: store_alias_count(ms2)
		same:      fz_state(ms2) == text
	}
	fz_call('store-close', [h2])
	eprintln('[p26x freeze ${tag}] on=${on} freezes=${r.freezes} encodes-under-lock=${r.encodes} lineage-encodes=${r.lin_enc} acts=${r.acts}/${r.reacts} roots=${r.roots}/${r.reroots} aliases=${r.aliases}/${r.realiases} same=${r.same}')
	return r
}

// every doc's root, every alias and every lineage act, in order
fn fz_state(ms &MemStore) string {
	mut sb := []string{}
	for k in store_root_keys(ms) {
		sb << '${k}=${(store_root(ms, k) or { []u8{} }).hex()}'
	}
	for a in store_alias_names(ms) {
		sb << '${a}->${store_alias(ms, a) or { '' }}'
	}
	for i in 0 .. store_adv_len(ms) {
		sb << store_lineage_act_record(store_adv_at(ms, i))
	}
	return sb.join('\n')
}

// red: with the switch on a freeze encodes nothing under the lock
fn test_a_freeze_encodes_nothing_under_the_lock() {
	r := fz_run('on', true)
	assert r.freezes >= 3, 'too few freezes to read: ${r}'
	assert r.encodes == 0, '${r.encodes} encodes under the lock in ${r.freezes} freezes'
	assert r.reacts == r.acts && r.reroots == r.roots && r.realiases == r.aliases && r.same
}

// red (the first half, the lineage tail): with the switch on a freeze
// encodes no lineage tail under the lock — the job encodes it and writes the
// sidecar's floor records; every act reads back after the joins and a reopen
fn test_a_freeze_encodes_no_lineage_tail_under_the_lock() {
	r := fz_run('lin', true)
	assert r.freezes >= 3, 'too few freezes to read: ${r}'
	assert r.lin_enc == 0, '${r.lin_enc} lineage tail encodes under the lock in ${r.freezes} freezes'
	assert r.reacts == r.acts && r.reroots == r.roots && r.realiases == r.aliases && r.same
}

// the landing defaults (LEADIO on, REFSRAW=0 LINRAW=0): the freeze encodes
// the refs level and the lineage tail in memory under its lock (the job
// writes them), and every doc, alias and act reads back after the joins and
// a reopen
fn test_the_landing_freeze_encodes_in_memory_and_reads_back() {
	r := fz_run_raw('land', true, false)
	assert r.freezes >= 3, 'too few freezes to read: ${r}'
	assert r.encodes >= r.freezes, '${r.encodes} encodes under the lock in ${r.freezes} freezes'
	assert r.lin_enc >= 1
	assert r.reacts == r.acts && r.reroots == r.roots && r.realiases == r.aliases && r.same
}

// off: the base encodes under the lock, and reads back the same
fn test_the_switch_off_encodes_at_the_freeze() {
	r := fz_run('off', false)
	assert r.freezes >= 3
	assert r.encodes >= r.freezes
	assert r.lin_enc >= 1
	assert r.reacts == r.acts && r.reroots == r.roots && r.realiases == r.aliases && r.same
}
