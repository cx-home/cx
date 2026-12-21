module store

// cx-platform-store#151 S1 (store judge design-store151h, 09:43 ET 12-09):
// Row A appends 60 pages at `barrier` to a fresh file:// store and makes 60
// F_BARRIERFSYNC and 4 F_FULLFSYNC. The 4 full flushes are one-time, at the
// store's creation: the active log's header at create, and the first flush's
// new pack + manifest files. A new file's first sync honours the level of the
// commit that asked for it: at `barrier` the store makes no full flush at all;
// at `full` every commit still makes its full flush.
//
// (1) a fresh store, 3 pages of append-all at `barrier`: 0 full flushes from
//     the open on, every page one barrier flush at least;
// (2) a fresh store, 3 pages of append-all at `full`: one full flush a page
//     at least (a `full` commit stays full);
// (3) the `barrier` store reopened: head 600, every entry read back.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn s1_ev(i int) cx.Node {
	id := 'r-${i}'
	return (cx.parse('[delta op=:create identity="${id}" [record [id "${id}"] [name "Account x"] [email "u@example.test"]]]') or {
		panic('parse')
	}).elements[0]
}

fn s1_attr(durability string) cx.Node {
	mut es := []cx.MapEntry{}
	es << cx.mk_entry('stream', cx.mk_string('t/x'))
	es << cx.mk_entry('actor', cx.mk_string('service:t'))
	es << cx.mk_entry('authority', cx.mk_string('binding:t'))
	es << cx.mk_entry('durability', cx.mk_string(durability))
	return cx.mk_map(es)
}

fn s1_open(url string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
}

fn s1_page(j cx.Node, page int, durability string) {
	mut evs := []cx.Node{}
	for k in 0 .. 200 {
		evs << s1_ev(page * 200 + k)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), s1_attr(durability)]) or {
		panic('append-all')
	}
	assert !is_err_value(r), render_canonical(r)
}

fn s1_head(j cx.Node) int {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('t/x')]) or { return -1 }
	if !h.is_element() {
		return 0
	}
	s := jrn_entry_attr(h.element(), 'seq')
	return if s == '' { 0 } else { s.int() }
}

fn s1_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn s1_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx-s1-151-${tag}-${os.getpid()}')
}

fn test_barrier_rows_make_no_full_flush_from_create_151() {
	caps_set_all()
	root := s1_root('b')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	f0 := cxstore.sync_count_full()
	b0 := cxstore.sync_count_barrier()
	cxstore.sync_by_file_begin()
	j := s1_open('file://${root}/s')
	for page in 0 .. 3 {
		s1_page(j, page, 'barrier')
	}
	byf := cxstore.sync_by_file_end()
	full := cxstore.sync_count_full() - f0
	bar := cxstore.sync_count_barrier() - b0
	println('S1 barrier: ${full} full, ${bar} barrier flushes for open + 3 pages; by file ${byf}')
	assert full == 0, 'a barrier store made ${full} full flushes from its creation on (by file ${byf}); a new file\'s first sync honours the commit level'
	assert bar >= 3, '${bar} barrier flushes for 3 barrier pages'
	assert s1_head(j) == 600
	s1_close(j)
	// (3) reopened: every entry there
	j2 := s1_open('file://${root}/s')
	assert s1_head(j2) == 600, 'reopened head ${s1_head(j2)}'
	for seq in [1, 200, 201, 600] {
		r := journal_stdlib_builtin('journal-read', [j2, cx.mk_int(seq), cx.mk_string('t/x')]) or {
			panic('read')
		}
		assert !is_err_value(r) && render_canonical(r).contains('r-${seq - 1}'), 'read ${seq}: ${render_canonical(r)}'
	}
	s1_close(j2)
}

fn test_full_rows_keep_one_full_flush_a_commit_151() {
	caps_set_all()
	root := s1_root('f')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := s1_open('file://${root}/s')
	s1_page(j, 0, 'full')
	for page in 1 .. 4 {
		f0 := cxstore.sync_count_full()
		s1_page(j, page, 'full')
		full := cxstore.sync_count_full() - f0
		assert full >= 1, 'page ${page} at full made ${full} full flushes'
	}
	assert s1_head(j) == 800
	s1_close(j)
}
