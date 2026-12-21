module store

// cx-private#2037 W2 (64 writers on one journal, flush per ack): a journal
// loads a named stream's head on its first touch (named_lazy, every open since
// the lazy reopen) — and read it through the store's guarded funnel before the
// append took the store's op-lock. The handle's jmu is let go while an append
// waits for its group commit (cx-platform-store#17), so the next writer's first
// touch met the commit leader holding the op-lock and was refused:
// 'CXER1140 E_STORE_HANDLE_RACE … a Store is single-owner' at 4 writers of the
// W2 cx arm (store-read, issuecomment-7265866714). Every writer's append on
// fresh streams of one handle lands, each stream its own chain.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn jlt_writer(j cx.Node, w int, per int) []string {
	mut bad := []string{}
	for i in 0 .. per {
		ev := (cx.parse('[put w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:w${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('a${w}-${i}')),
			cx.mk_entry('durability', cx.mk_string('full')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or {
			bad << 'a${w}-${i}: none'
			continue
		}
		if is_err_value(r) {
			bad << 'a${w}-${i}: ${render_canonical(r)}'
		}
	}
	return bad
}

fn test_writers_on_one_handle_touch_fresh_streams_without_a_handle_race_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lazy_race_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	writers := 16
	per := 40
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn jlt_writer(j, w, per)
	}
	mut bad := []string{}
	for t in ts {
		bad << t.wait()
	}
	assert bad.len == 0, '${bad.len} of ${writers * per} appends refused, first: ${bad[0] or { '' }}'
	for w in [0, writers - 1] {
		for i in [0, per - 1] {
			h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('a${w}-${i}')]) or {
				panic('head')
			}
			assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '1', 'stream a${w}-${i}: ${render_canonical(h)}'
		}
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
