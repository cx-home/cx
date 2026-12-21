module store

import code { caps_set_all, err_code_of, is_err_value, render_canonical }
import cx
import cxstore
import os

// W1-DUR (store.md §10.1, RULED 2026-10-14): the store is power-loss durable
// by default — a commit's flush is F_FULLFSYNC on macOS (fsync elsewhere);
// barrier and none are named opt-ins, per open (`durability=`) or per commit
// (the `durability` opt of put-doc / a journal append), and a group commit
// flushes once at the strongest level its batch asked for.

fn dur_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_dur_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn dur_open(url string, level string) cx.Node {
	if level == '' {
		return store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
	}
	return store_stdlib_builtin('store-open-opts', [cx.mk_string(url),
		cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('open') }
}

fn dur_put(h cx.Node, i int, level string) cx.Node {
	d := cx.parse('[like i="${i}"]') or { panic(err) }
	if level == '' {
		return store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put') }
	}
	return store_stdlib_builtin('store-put-doc', [h, d.elements[0],
		cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('put') }
}

// the flush calls a put made: (F_FULLFSYNC, F_BARRIERFSYNC, fsync) deltas
fn dur_counts() (u64, u64, u64) {
	return cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
}

fn test_a_default_store_commits_power_loss_durable() {
	caps_set_all()
	root := dur_root('default')
	defer {
		os.rmdir_all(root) or {}
	}
	h := dur_open('file://${root}', '')
	dur_put(h, 0, '') // creates the log (its header flush is full at any level)
	f0, b0, s0 := dur_counts()
	for i in 1 .. 6 {
		dur_put(h, i, '')
	}
	f1, b1, s1 := dur_counts()
	$if macos {
		assert f1 - f0 >= 5, 'every default commit is an F_FULLFSYNC: ${f1 - f0}'
		assert b1 == b0
	} $else {
		assert s1 - s0 >= 5, 'every default commit flushes: ${s1 - s0}'
	}
	_ = s0
	_ = s1
	store_stdlib_builtin('store-close', [h]) or {}
}

fn test_none_and_barrier_are_named_opt_ins() {
	caps_set_all()
	root := dur_root('optin')
	defer {
		os.rmdir_all(root) or {}
	}
	// the open names none: commits make no device flush
	h := dur_open('file://${root}', 'none')
	dur_put(h, 0, '')
	f0, b0, s0 := dur_counts()
	for i in 1 .. 6 {
		dur_put(h, i, '')
	}
	f1, b1, s1 := dur_counts()
	assert f1 == f0 && b1 == b0 && s1 == s0, 'a none store flushes nothing per commit: ${f1 - f0} ${b1 - b0} ${s1 - s0}'
	// a commit names barrier on that store
	dur_put(h, 6, 'barrier')
	f2, b2, s2 := dur_counts()
	$if macos {
		assert b2 - b1 == 1 && f2 == f1, 'the barrier commit: ${b2 - b1} barrier, ${f2 - f1} full, ${s2 - s1} fsync'
	} $else {
		assert s2 - s1 == 1
	}
	_ = s2
	// a commit names full on that store
	dur_put(h, 7, 'full')
	f3, _, s3 := dur_counts()
	$if macos {
		assert f3 - f2 == 1, 'the full commit: ${f3 - f2}'
	} $else {
		assert s3 - s2 == 1
	}
	_ = s3
	store_stdlib_builtin('store-close', [h]) or {}
	// every commit reads back after a reopen at the default level
	h2 := dur_open('file://${root}', '')
	l := store_stdlib_builtin('store-list-docs', [h2]) or { panic('list') }
	assert l.element().items.len == 8
	store_stdlib_builtin('store-close', [h2]) or {}
}

fn test_a_level_that_names_nothing_refuses() {
	caps_set_all()
	root := dur_root('refuse')
	defer {
		os.rmdir_all(root) or {}
	}
	r := store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([sw_kv('durability', cx.mk_string('sometimes'))])]) or { panic('open') }
	assert is_err_value(r) && err_code_of(r).contains('CXER1100'), 'open: ${render_canonical(r)}'
	h := dur_open('file://${root}', '')
	p := dur_put(h, 0, 'mostly')
	assert is_err_value(p) && err_code_of(p).contains('CXER1100'), 'put: ${render_canonical(p)}'
	l := store_stdlib_builtin('store-list-docs', [h]) or { panic('list') }
	assert l.element().items.len == 0, 'a refused commit stages nothing'
	store_stdlib_builtin('store-close', [h]) or {}
}

// writers on one root: a batch flushes once, at its strongest level — W
// writers asking barrier make barrier flushes only, never more flushes than
// commits
fn test_a_group_commit_flushes_at_its_batch_level() {
	caps_set_all()
	root := dur_root('batch')
	defer {
		os.rmdir_all(root) or {}
	}
	writers := 8
	per := 20
	mut hs := []cx.Node{}
	for _ in 0 .. writers {
		hs << dur_open('file://${root}', '')
	}
	dur_put(hs[0], -1, '')
	f0, b0, _ := dur_counts()
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn dur_writer(hs[w], w, per, 'barrier')
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * per
	f1, b1, _ := dur_counts()
	$if macos {
		assert f1 == f0, 'no commit asked full: ${f1 - f0}'
		assert b1 > b0 && b1 - b0 <= u64(writers * per), 'barrier flushes: ${b1 - b0}'
	}
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

fn dur_writer(h cx.Node, w int, per int, level string) int {
	mut ok := 0
	for i in 0 .. per {
		r := dur_put(h, w * 1000 + i, level)
		if !is_err_value(r) {
			ok++
		}
	}
	return ok
}
