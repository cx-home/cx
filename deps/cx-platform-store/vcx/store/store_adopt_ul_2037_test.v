module store

// cx-private#2037 piece P24X step 2 (design-private2037u 02:27 / 02:46,
// CX_2037_LEADIO=1): a background checkpoint's adopt under the store lock is
// the swap alone. The manifest (and a log-riding sidecar) is renamed by the
// job, the new stack built there; the retired levels close and the files no
// stack names are swept after the lock is let go; the filters of the new
// stacks are not built under the lock. Counted: g_adopt_lockops — the file
// operations, level closes and filter covers an adopt makes while it holds
// the lock (off: the rename at least, every adopt).
import os
import code { render_canonical }
import cx

// L1-A (design-private2037y 13:22, RULING EXCEPT-2037 (b)): a run sets the
// switches it reads and puts back what it found — the landing env holds for
// the tests after it, ON and OFF
const aul_unset = '<unset>'

fn aul_env_set(kv map[string]string) map[string]string {
	mut old := map[string]string{}
	for k, v in kv {
		old[k] = os.getenv_opt(k) or { aul_unset }
		if v == aul_unset {
			os.unsetenv(k)
		} else {
			os.setenv(k, v, true)
		}
	}
	return old
}

fn aul_env_back(old map[string]string) {
	for k, v in old {
		if v == aul_unset {
			os.unsetenv(k)
		} else {
			os.setenv(k, v, true)
		}
	}
}

fn aul_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_store_adoptul_${tag}_${os.getpid()}')
}

fn aul_put(mut ms MemStore, n int) string {
	doc := cx.parse('[entry [n ${n}]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	return h
}

struct AulRun {
	adopts  u64
	lockops u64
	docs    int
}

// aul_run — 12 flushes of 20 puts each on a background-checkpointing store
// (refs floor 12; `cap` the merge cap, 0 the default), each job joined; then
// a reopen reads every doc, and no refs level file is left that the stack
// does not name
fn aul_run(tag string, on bool, cap int) AulRun {
	old_env := aul_env_set({
		'CX_2037_LEADIO': if on { '1' } else { '0' }
	})
	defer {
		aul_env_back(old_env)
	}
	root := aul_root(tag)
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	ms.refs_floor = 12
	if cap > 0 {
		ms.cold_cap = cap
	}
	mut keys := []string{}
	mut n := 0
	for _ in 0 .. 20 {
		keys << aul_put(mut ms, n)
		n++
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	ms.bg_ckpt = true
	a0 := g_adopt_n
	l0 := g_adopt_lockops
	for flush in 0 .. 12 {
		for _ in 0 .. 20 {
			keys << aul_put(mut ms, n)
			n++
		}
		store_cxpack_flush(mut ms) or { panic('flush ${flush}: ${err.msg()}') }
		store_ckpt_join(mut ms)
	}
	r := AulRun{
		adopts:  g_adopt_n - a0
		lockops: g_adopt_lockops - l0
		docs:    keys.len
	}
	// the files: every refs level on disk is one the stack names
	mut named := []string{}
	if ms.cold != unsafe { nil } {
		named = ms.cold.names.clone()
	}
	for e in os.ls(root) or { []string{} } {
		if e.starts_with(cxpack_refs_prefix) && !e.starts_with(cxpack_sfilt_prefix) {
			assert e in named, '${e} left on disk, the stack names ${named}'
		}
	}
	// a reopen reads every doc
	mut cr := &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		read_only: true
	}
	cr.refs_floor = 12
	store_cxpack_load(mut cr) or { panic('reopen: ${err.msg()}') }
	assert store_root_count(cr) == keys.len, 'reopened ${store_root_count(cr)} docs of ${keys.len}'
	for k in keys {
		assert store_root(cr, k) or { []u8{} } == store_root(ms, k) or { []u8{} }, 'doc ${k} reopened'
	}
	eprintln('[p24x adopt ${tag}] on=${on} cap=${cap} adopts=${r.adopts} lockops=${r.lockops} docs=${r.docs}')
	return r
}

// red: with the switch on an adopt makes no file operation, level close or
// filter cover under the lock (base: the manifest rename, the closes, the
// sweep, every adopt)
fn test_an_adopt_makes_no_file_operation_under_the_lock() {
	r := aul_run('on', true, 0)
	assert r.adopts >= 3, 'too few adopts to read: ${r}'
	assert r.lockops == 0, '${r.lockops} file operations / closes / covers under the lock in ${r.adopts} adopts'
}

// with capped levels (merge cap 64) the filters cover new levels: not under the lock either
// (the precise table: CX_2037_SFPREC=1 — the Bloom keeps today's cover; P26X)
// L1-A: the precise table's path, SFSMALL pinned off whatever the env (the
// small filter's own contract: the SFSMALL twin below)
fn test_an_adopt_covers_no_filter_level_under_the_lock() {
	old := aul_env_set({
		'CX_2037_SFPREC':  '1'
		'CX_2037_SFSMALL': '0'
	})
	defer {
		aul_env_back(old)
	}
	r := aul_run('oncap', true, 64)
	assert r.adopts >= 3, 'too few adopts to read: ${r}'
	assert r.lockops == 0, '${r.lockops} file operations / closes / covers under the lock in ${r.adopts} adopts'
}

// off restores the base
fn test_the_switch_off_adopts_under_the_lock() {
	r := aul_run('off', false, 0)
	assert r.adopts >= 3, 'too few adopts to read: ${r}'
	assert r.lockops >= r.adopts
}

// L1-A (design-private2037y 13:22, RULING EXCEPT-2037 (b)) — the SFSMALL twin:
// with the small filter (CX_2037_SFSMALL=1) and its keys hashed by the job
// (CX_2037_SFPREPJOB=1, the landing env) an adopt still attaches the newly
// capped levels to the filter under the lock (SFSMALL keeps today's cover),
// but it hashes no key there and makes no file operation or level close
// under it: every lock op it makes is a cover
fn test_an_sfsmall_adopt_hashes_no_key_and_makes_no_file_operation_under_the_lock() {
	old := aul_env_set({
		'CX_2037_SFPREC':    '1'
		'CX_2037_SFSMALL':   '1'
		'CX_2037_SFPREPJOB': '1'
	})
	defer {
		aul_env_back(old)
	}
	c0 := g_adopt_covers
	k0 := g_adopt_khash
	r := aul_run('small', true, 64)
	covers := g_adopt_covers - c0
	khash := g_adopt_khash - k0
	assert r.adopts >= 3, 'too few adopts to read: ${r}'
	assert khash == 0, '${khash} key hashes computed under an adopt lock in ${r.adopts} adopts'
	assert r.lockops == covers, '${r.lockops - covers} file operations / closes under the lock in ${r.adopts} adopts (besides ${covers} covers)'
}
