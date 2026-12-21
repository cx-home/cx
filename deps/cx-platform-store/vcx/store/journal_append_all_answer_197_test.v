module store

import code { caps_set_all, is_err_value, render_canonical }
import os
import cx

// https://github.com/cx-home/cx-platform-store/issues/197 (RULING (DISPATCHER, NO-ASKS-1)
// 08:56 ET 12-14): journal-append-all's `$opts` `answer: "last"` answers a sequence of the
// batch's last entry alone; "all", the default, answers every entry, unchanged.
//   (1) two stores given the same pages, one asking "last" and one the default: each "last"
//       answer is one entry, byte-equal to the default answer's last, and the two journals read
//       the same entries and head after — on the run lane (file://, the page writer builds
//       that entry alone), with the lane off (the classic form, cut to it) and on mem://;
//   (2) a named stream as the default stream;
//   (3) answer "all" is the default answer, byte-equal;
//   (4) any other answer refuses the batch (CXER4610) and writes nothing;
//   (5) an empty batch answers an empty sequence either way.

fn ans_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_aa_ans_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn ans_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn ans_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [n ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn ans_page(j cx.Node, from int, n int, stream string, answer string) cx.Node {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << ans_event(i)
	}
	mut args := [j, store_seq(evs), cx.mk_map(at)]
	if answer != '' {
		args << cx.mk_map([cx.mk_entry('answer', cx.mk_string(answer))])
	}
	return journal_stdlib_builtin('journal-append-all', args) or { panic('append-all ${from}') }
}

fn ans_items(r cx.Node) []cx.Node {
	assert !is_err_value(r), render_canonical(r)
	return store_seq_items(r)
}

fn ans_head(j cx.Node, stream string) string {
	mut args := [j]
	if stream != '' {
		args << cx.mk_string(stream)
	}
	r := journal_stdlib_builtin('journal-head', args) or { return '' }
	return render_canonical(r)
}

fn ans_read(j cx.Node, seq int, stream string) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string(stream)]) or {
		return ''
	}
	return render_canonical(r)
}

fn ans_pair(url_a string, url_b string, stream string, lane bool) {
	was := g_jrn_run_lane
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = was
	}
	ja := ans_open(url_a)
	jb := ans_open(url_b)
	mut from := 1
	for n in [1, 7, 250, 1000, 3] {
		all := ans_items(ans_page(ja, from, n, stream, ''))
		last := ans_items(ans_page(jb, from, n, stream, 'last'))
		assert all.len == n
		assert last.len == 1, '${url_b} lane=${lane}: answer "last" gave ${last.len} entries for ${n}'
		assert render_canonical(last[0]) == render_canonical(all.last()), '${url_b} lane=${lane}: the last entry differs at ${from}'
		from += n
	}
	assert ans_head(ja, stream) == ans_head(jb, stream)
	for seq in [1, 2, 8, 258, 1257, from - 1] {
		assert ans_read(ja, seq, stream) == ans_read(jb, seq, stream), 'seq ${seq}'
	}
	journal_stdlib_builtin('journal-close', [ja]) or { cx.mk_null() }
	journal_stdlib_builtin('journal-close', [jb]) or { cx.mk_null() }
}

fn test_answer_last_is_the_last_entry_of_the_whole_answer_197() {
	d := ans_dir('pair')
	defer {
		os.rmdir_all(d) or {}
	}
	ans_pair('file://${d}/a', 'file://${d}/b', '', true)
	ans_pair('file://${d}/c', 'file://${d}/d', 'orders', true)
	ans_pair('file://${d}/e', 'file://${d}/f', '', false)
	ans_pair('mem://aa-ans-a', 'mem://aa-ans-b', '', true)
	ans_pair('mem://aa-ans-c', 'mem://aa-ans-d', 'orders', false)
}

fn test_answer_all_is_the_default_answer_197() {
	d := ans_dir('all')
	defer {
		os.rmdir_all(d) or {}
	}
	was := g_jrn_run_lane
	g_jrn_run_lane = true
	defer {
		g_jrn_run_lane = was
	}
	ja := ans_open('file://${d}/a')
	jb := ans_open('file://${d}/b')
	for from in [1, 51] {
		da := render_canonical(ans_page(ja, from, 50, '', ''))
		db := render_canonical(ans_page(jb, from, 50, '', 'all'))
		assert da == db
	}
	journal_stdlib_builtin('journal-close', [ja]) or { cx.mk_null() }
	journal_stdlib_builtin('journal-close', [jb]) or { cx.mk_null() }
}

fn test_answer_other_refuses_and_writes_nothing_197() {
	d := ans_dir('bad')
	defer {
		os.rmdir_all(d) or {}
	}
	j := ans_open('file://${d}/a')
	_ := ans_items(ans_page(j, 1, 5, '', ''))
	h0 := ans_head(j, '')
	for bad in ['first', 'none', 'LAST'] {
		r := ans_page(j, 6, 5, '', bad)
		assert is_err_value(r), 'answer "${bad}" did not refuse'
		assert render_canonical(r).contains('CXER4610'), render_canonical(r)
		assert ans_head(j, '') == h0, 'answer "${bad}" moved the head'
	}
	// (5) an empty batch: an empty sequence, with either answer
	for a in ['', 'last', 'all'] {
		mut args := [j, store_seq([]cx.Node{}),
			cx.mk_map([cx.mk_entry('actor', cx.mk_string('a')), cx.mk_entry('authority', cx.mk_string('b'))])]
		if a != '' {
			args << cx.mk_map([cx.mk_entry('answer', cx.mk_string(a))])
		}
		r := journal_stdlib_builtin('journal-append-all', args) or { panic('empty') }
		assert ans_items(r).len == 0
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}
