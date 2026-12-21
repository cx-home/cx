module store

// journal_run_oversize_55_test.v — cx-platform-connector#55 piece P7 F1 (design-connector55c,
// re-plan 4 issuecomment-7867442933 + re-plan 5 issuecomment-7867711320). The L1 split
// (issuecomment-7867055631) read a 4 MB `$fabric:publish` at 99.5 ms on the daemon, six
// whole-document passes. Five are the journal's: the run lane's test of an event never looked
// at its size, so every journal-append site took the lane, wrote the whole payload (render,
// parse, render: jrn_run_payload -> jrn_run_payload_node -> cx_text_canonical) and only then
// refused it at the 64 KiB lane bound — three times (the funnel, jrn_run_spec, jrn_run_append)
// — and the refused spec dropped the payload's put prep, so the classic append prepped the
// document a second time.
//   red/green: one append of a parsed `[order k='1' '<100 KiB>']` (the daemon's shape) on
//   mem:// makes NO run-lane payload write and ONE put prep of the document; before the fix:
//   three payload writes and two preps. A 1 KiB event still takes the lane (one write).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import strings

fn jov_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jov_event(k int, n int) cx.Node {
	body := strings.repeat(`x`, n)
	return (cx.parse("[order k='${k}' '${body}']") or { panic('parse') }).elements[0]
}

fn jov_append(j cx.Node, ev cx.Node) cx.Node {
	at := [cx.mk_entry('stream', cx.mk_string('t/x')), cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('fabric:publish'))]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at)]) or {
		panic('append')
	}
	assert !is_err_value(r), render_canonical(r)
	return r
}

fn test_oversize_event_makes_no_lane_payload_write_and_one_prep_55() {
	g_jrn_run_lane = true
	j := jov_open('mem://jov55')
	// warm: the writer's first-answer check and the journal's first append are not the row
	jov_append(j, jov_event(0, 1024))
	jov_append(j, jov_event(1, 200 * 1024))
	for i in 0 .. 3 {
		ev := jov_event(10 + i, 100 * 1024)
		w0 := g_jrn_pay_seen
		p0 := g_store_prep_doc_n
		r := jov_append(j, ev)
		writes := g_jrn_pay_seen - w0
		preps := g_store_prep_doc_n - p0
		println('F1 oversize append ${i}: ${writes} run-lane payload writes, ${preps} put preps (${render_canonical(r).len} B entry)')
		assert writes == 0, 'a 100 KiB event made ${writes} run-lane payload writes (want 0: over the 64 KiB lane bound before any write)'
		assert preps == 1, 'a 100 KiB event was prepped ${preps} times (want 1: the funnel\'s prep carried to the classic append)'
	}
	// a small event still takes the lane
	w0 := g_jrn_pay_seen
	jov_append(j, jov_event(20, 1024))
	assert g_jrn_pay_seen - w0 >= 1, 'a 1 KiB event left the run lane'
}

// the oversize event reads back as appended (the classic route's text and address)
fn test_oversize_event_reads_back_55() {
	g_jrn_run_lane = true
	j := jov_open('mem://jov55b')
	ev := jov_event(7, 70 * 1024)
	r := jov_append(j, ev)
	got := journal_stdlib_builtin('journal-read', [j, cx.mk_int(r.element().attr('seq').i64()), cx.mk_string('t/x')]) or {
		panic('read')
	}
	assert !is_err_value(got), render_canonical(got)
	assert render_canonical(got).contains(render_canonical(ev)), 'read-back lost the payload'
	assert render_canonical(r).contains('hash=')
}
