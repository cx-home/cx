module store

// cx-platform-store#151: every append to a stream checks the stream's adapter
// declaration (adapter-is-only-client). The check read the declaration's doc
// and decoded it on every append — ~5 % of an append's CPU on the
// cx-platform-connector#75 row (the 12,000 deltas sync appends to its
// declared stream). The doc is content-addressed: the alias is read each
// append (a declaration made or moved by another handle is seen at once),
// the doc behind it once per address. Counted: declaration docs read over 200
// appends of the declared writer — at most one; and the answers are those of
// before: another writer is refused, the declared writer appends, a stream
// with no declaration takes any writer, and a second handle on the same root
// is refused the same way.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

fn dm_append(j cx.Node, stream string, i int, actor string) string {
	ev := (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string(actor)),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn dm_open(url string, opts ?cx.Node) cx.Node {
	mut args := [cx.mk_string(url), cx.mk_string('tenant-1')]
	if o := opts {
		args << o
	}
	return journal_stdlib_builtin('journal-open', args) or { panic('open ${url}') }
}

fn dm_side(url string) {
	j := dm_open(url, live_adapter_jopts('t/x', ':snapshot-diff', 'service:t'))
	// the first append reads the declaration once
	assert dm_append(j, 't/x', 0, 'service:t') == '', '${url}: the declared writer appends'
	r0 := stdatomic.load_u64(&g_jrn_decl_reads)
	for i in 1 .. 201 {
		assert dm_append(j, 't/x', i, 'service:t') == '', '${url}: append ${i}'
	}
	reads := stdatomic.load_u64(&g_jrn_decl_reads) - r0
	println('DECL-MEMO ${url}: ${reads} declaration doc reads over 200 appends')
	assert reads <= 1, '${url}: ${reads} declaration doc reads over 200 appends of the declared writer (one an append before the memo)'
	// another writer, after the memo: refused as ever
	other := dm_append(j, 't/x', 201, 'service:other')
	assert other.contains('E_LIVE_EXCLUSIVE_WRITER'), '${url}: another writer on the declared stream: ${other}'
	assert dm_append(j, 't/x', 202, 'service:t') == '', '${url}: the declared writer appends after a refusal'
	// a stream with no declaration takes any writer
	assert dm_append(j, 't/y', 1, 'service:other') == '', '${url}: an undeclared stream'
	assert dm_append(j, 't/y', 2, 'service:t') == '', '${url}: an undeclared stream, a second writer'
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('t/x')]) or { panic('head') }
	assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '202', '${url}: head of t/x: ${render_canonical(h)}'
}

fn test_an_appends_declaration_doc_is_read_once_per_address_151() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_decl_memo_151_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	dm_side('mem://decl-memo-151')
	dm_side('file://${root}/a')
	// a second handle on the same root: the declaration stands for it too
	j2 := dm_open('file://${root}/a', none)
	other := dm_append(j2, 't/x', 300, 'service:other')
	assert other.contains('E_LIVE_EXCLUSIVE_WRITER'), 'reopened: another writer on the declared stream: ${other}'
	assert dm_append(j2, 't/x', 301, 'service:t') == '', 'reopened: the declared writer appends'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
