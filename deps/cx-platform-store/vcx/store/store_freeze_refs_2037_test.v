module store

// cx-private#2037 piece P26X step 2b (design-private2037w 05:07 / 05:25, the
// freeze's REFS LEVEL half; switch CX_2037_LEADIO=1): whatever the freeze
// hands the job, a doc or alias deleted (or an alias re-pointed) BETWEEN a
// freeze and its adopt reads as the delete left it before the adopt, after
// it and after a reopen — 0 resurrections — and every other doc and alias
// the frozen state holds reads back. The job is held at its start
// (g_ckpt_gate) so the window is certain. Counted with it: the refs level
// encodes the freeze made under the lock (g_freeze_encodes less the lineage
// tail's; green 0).
import code { caps_set_all }
import cx
import os

fn fr_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn fr_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn fr_put(h cx.Node, text string) string {
	r := fr_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn fr_has_doc(ms &MemStore, k string) bool {
	store_root(ms, k) or { return false }
	return true
}

fn fr_has_alias(ms &MemStore, a string) bool {
	store_alias(ms, a) or { return false }
	return true
}

struct FrView {
mut:
	gone_docs  int // the deleted docs that read absent
	gone_als   int // the deleted aliases that read absent
	moved_als  int // the re-pointed aliases that read their new doc
	kept_docs  int // the frozen docs not deleted that read back
	kept_als   int
}

fn fr_view(ms &MemStore, gone []string, gone_a []string, moved map[string]string, kept []string, kept_a map[string]string) FrView {
	mut v := FrView{}
	for k in gone {
		if !fr_has_doc(ms, k) {
			v.gone_docs++
		}
	}
	for a in gone_a {
		if !fr_has_alias(ms, a) {
			v.gone_als++
		}
	}
	for a, d in moved {
		if (store_alias(ms, a) or { '' }) == d {
			v.moved_als++
		}
	}
	for k in kept {
		if fr_has_doc(ms, k) {
			v.kept_docs++
		}
	}
	for a, d in kept_a {
		if (store_alias(ms, a) or { '' }) == d {
			v.kept_als++
		}
	}
	return v
}

// cx-private#2037 L2 (landing defaults): `raw` — the freeze hands the hot
// refs over raw (CX_2037_REFSRAW=1 CX_2037_LINRAW=1), the freeze the red was
// written over; the landing env runs them =0 (the freeze encodes the level in
// memory under its lock), now the default
fn fr_run(tag string, on bool) (FrView, FrView, FrView, u64, int, int, int, u64) {
	return fr_run_raw(tag, on, true)
}

fn fr_run_raw(tag string, on bool, raw bool) (FrView, FrView, FrView, u64, int, int, int, u64) {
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
		g_ckpt_gate = 0
	}
	dir := os.join_path(os.temp_dir(), 'cx_freeze_refs_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := fr_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	// a first checkpoint (its base) adopted, then the held one
	mut docs := []string{}
	mut als := map[string]string{}
	for i in 0 .. 20 {
		docs << fr_put(h, '[doc base=${i}]')
	}
	store_ckpt_join(mut ms)
	g_ckpt_gate = 1
	f0 := g_freeze_n
	e0 := g_freeze_encodes - g_freeze_lin_encodes
	k0 := g_freeze_refs_keys
	mut i := 0
	for g_freeze_n == f0 && i < 200 {
		d := fr_put(h, '[doc n=${i}]')
		docs << d
		if i % 3 == 0 {
			fr_call('store-set-alias', [h, store_str('a${i}'), store_str(d)])
			als['a${i}'] = d
		}
		i++
	}
	assert g_freeze_n > f0, 'no freeze in ${i} puts'
	assert ms.ckpt_job != unsafe { nil }, 'the freeze left no job in flight'
	// the window: delete frozen docs (base and hot ones), delete and re-point frozen aliases
	mut gone := []string{}
	mut kept := []string{}
	for j, d in docs {
		if j % 4 == 1 {
			fr_call('store-delete-doc', [h, store_str(d)])
			gone << d
		} else {
			kept << d
		}
	}
	mut gone_a := []string{}
	mut moved := map[string]string{}
	mut kept_a := map[string]string{}
	mut n := 0
	for a, d in als {
		if d in gone {
			gone_a << a // a deleted doc's alias goes with it or reads absent below
			fr_call('store-delete-alias', [h, store_str(a)])
		} else if n % 2 == 0 {
			fr_call('store-delete-alias', [h, store_str(a)])
			gone_a << a
		} else if kept.len > 0 {
			nd := kept[n % kept.len]
			fr_call('store-set-alias', [h, store_str(a), store_str(nd)])
			moved[a] = nd
		} else {
			kept_a[a] = d
		}
		n++
	}
	before := fr_view(ms, gone, gone_a, moved, kept, kept_a)
	g_ckpt_gate = 0
	store_ckpt_join(mut ms)
	after := fr_view(ms, gone, gone_a, moved, kept, kept_a)
	enc := g_freeze_encodes - g_freeze_lin_encodes - e0
	fk := g_freeze_refs_keys - k0
	fr_call('store-close', [h])
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms2 := fr_ms(h2)
	reopen := fr_view(ms2, gone, gone_a, moved, kept, kept_a)
	fr_call('store-close', [h2])
	eprintln('[p26x refs ${tag}] on=${on} refs-encodes-under-lock=${enc} refs-keys-under-lock=${fk} gone ${gone.len} docs / ${gone_a.len} aliases, moved ${moved.len}, kept ${kept.len} / ${kept_a.len}: before=${before} after=${after} reopen=${reopen}')
	return before, after, reopen, enc, gone.len, gone_a.len, moved.len, fk
}

fn fr_check(v FrView, gone int, gone_a int, moved int, when string) {
	assert v.gone_docs == gone, '${gone - v.gone_docs} deleted docs read back ${when}'
	assert v.gone_als == gone_a, '${gone_a - v.gone_als} deleted aliases read back ${when}'
	assert v.moved_als == moved, '${moved - v.moved_als} re-pointed aliases read their old doc ${when}'
}

// the guard: 0 resurrections across the window, the adopt and a reopen
fn test_a_delete_between_freeze_and_adopt_stays_deleted() {
	b, a, r, _, g, ga, m, _ := fr_run('guard', true)
	fr_check(b, g, ga, m, 'before the adopt')
	fr_check(a, g, ga, m, 'after the adopt')
	fr_check(r, g, ga, m, 'after a reopen')
	assert b.kept_docs == a.kept_docs && a.kept_docs == r.kept_docs
}

// the guard under the landing defaults (LEADIO on, REFSRAW=0 LINRAW=0: the
// freeze encodes the level in memory under its lock): 0 resurrections too
fn test_a_delete_between_freeze_and_adopt_stays_deleted_landing() {
	b, a, r, enc, g, ga, m, _ := fr_run_raw('guardl', true, false)
	fr_check(b, g, ga, m, 'before the adopt (landing)')
	fr_check(a, g, ga, m, 'after the adopt (landing)')
	fr_check(r, g, ga, m, 'after a reopen (landing)')
	assert b.kept_docs == a.kept_docs && a.kept_docs == r.kept_docs
	assert enc >= 1, 'the landing freeze encodes its refs level in memory'
}

// red: the freeze encodes no refs level under the lock
fn test_a_freeze_encodes_no_refs_level_under_the_lock() {
	_, _, _, enc, _, _, _, fk := fr_run('enc', true)
	assert enc == 0, '${enc} refs level encodes under the lock'
	// P26X (2c): and walks no key of it under the lock (no list, no record map)
	assert fk == 0, '${fk} refs keys walked under the lock'
}

// off: the base, same reads
fn test_the_switch_off_reads_the_same() {
	b, a, r, enc, g, ga, m, _ := fr_run('off', false)
	fr_check(b, g, ga, m, 'before the adopt (off)')
	fr_check(a, g, ga, m, 'after the adopt (off)')
	fr_check(r, g, ga, m, 'after a reopen (off)')
	assert enc >= 1
}
