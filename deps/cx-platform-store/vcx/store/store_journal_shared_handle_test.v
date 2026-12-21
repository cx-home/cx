module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#17: threads appending on ONE journal handle (a server's
// request handlers sharing the handle it opened) share the store's group
// commit. The handle's mutex (#642) is let go while an append waits for its
// flush, so the next append stages meanwhile and one flush covers both. The
// chain stays one chain: every seq once, verify valid, the head the last seq,
// and the same after a reopen.

fn jsh_seq_of(n cx.Node) int {
	if n.is_element() {
		return jrn_entry_attr(n.element(), 'seq').int()
	}
	return -1
}

fn jsh_writer(j cx.Node, w int, per int) []int {
	mut seqs := []int{}
	for i in 0 .. per {
		ev := (cx.parse('[reaction w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		attribution := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, attribution]) or {
			panic('append: ${err.msg()}')
		}
		assert !is_err_value(r), 'append must succeed: ${render_canonical(r)}'
		seqs << jsh_seq_of(r)
	}
	return seqs
}

fn test_threads_on_one_handle_share_a_flush_and_keep_one_chain() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_shared_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}'
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
	writers := 16
	per := 20
	n := writers * per
	mut ts := []thread []int{}
	for w in 0 .. writers {
		ts << spawn jsh_writer(j, w, per)
	}
	mut seqs := []int{}
	for t in ts {
		seqs << t.wait()
	}
	seqs.sort()
	for i, s in seqs {
		assert s == i + 1, 'seq ${i + 1} answered ${s}: every append takes its own seq once'
	}
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	ms := store_lookup(jj.store_id) or { panic('store') }
	fl := store_group_commit_flushes(ms)
	assert fl > 0 && fl < u64(n), '${fl} flushes for ${n} appends on one handle: they did not share a flush'
	assert ms.gc_state.durable == ms.gc_staged
	head := journal_stdlib_builtin('journal-head', [j]) or { panic('head') }
	assert jsh_seq_of(head) == n, 'head ${jsh_seq_of(head)}, want ${n}'
	v := journal_stdlib_builtin('journal-verify', [j]) or { panic('verify') }
	assert v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true', 'verify: ${render_canonical(v)}'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('reopen')
	}
	head2 := journal_stdlib_builtin('journal-head', [j2]) or { panic('head') }
	assert jsh_seq_of(head2) == n, 'after a reopen the head is ${jsh_seq_of(head2)}, want ${n}'
	v2 := journal_stdlib_builtin('journal-verify', [j2]) or { panic('verify') }
	assert v2.is_element() && jrn_entry_attr(v2.element(), 'valid') == 'true'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
