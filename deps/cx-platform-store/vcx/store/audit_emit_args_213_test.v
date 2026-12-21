module store

// audit_emit_args_213_test.v — https://github.com/cx-home/cx-platform-store/issues/213:
// emit's append hands its arguments on and copies none of them: audit_privileged_append
// allocates what jrn_append_privileged allocates for the same append, whether or not the clock
// options are there (red: an argument list of three made and then grown for the fourth, an
// emit). Bytes allocated by this thread over 500 appends a round, rounds interleaved, on mem://;
// the stored entries are the same.
import code { caps_set_all, is_err_value, render_canonical }
import cx

const aea_n = 500

fn aea_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn aea_rec(i int) cx.Node {
	return (cx.parse("[audit module=connector action=:outbound actor='service:b' authority='binding:d' subject='s' decision=:announced at='2026-12-16T04:00:00.000Z' [detail [outbound seq=${i}]]]") or {
		panic('parse audit')
	}).elements[0]
}

fn aea_round(j cx.Node, at cx.Node, opts cx.Node, recs []cx.Node, emit bool) i64 {
	yes := cx.mk_bool(true)
	mut lists := [][]cx.Node{cap: recs.len}
	for r in recs {
		lists << if emit { [j, r, at, opts, yes] } else { [j, r, at, opts] }
	}
	a0 := gc_thread_allocated()
	for l in lists {
		res := if emit {
			audit_privileged_append(l)
		} else {
			jrn_append_privileged(l) or { panic('append') }
		}
		if is_err_value(res) {
			panic(render_canonical(res))
		}
	}
	return i64(gc_thread_allocated() - a0)
}

fn test_emit_copies_no_argument_213() {
	je := aea_open('mem://aea-emit-213')
	jp := aea_open('mem://aea-plain-213')
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:b')),
		cx.mk_entry('authority', cx.mk_string('binding:d')),
		cx.mk_entry('stream', cx.mk_string(audit_default_stream))])
	opts := cx.mk_map([cx.mk_entry('clock', cx.mk_string('2026-12-16T04:00:00.000Z'))])
	mut recs := []cx.Node{cap: aea_n}
	for i in 0 .. aea_n {
		recs << aea_rec(i)
	}
	mut best := i64(1) << 60
	for r in 0 .. 4 {
		e := aea_round(je, at, opts, recs, true)
		p := aea_round(jp, at, opts, recs, false)
		per := (e - p) / aea_n
		println('audit-emit-args 213: round ${r}: emit ${e / aea_n} B an append, the journal append ${p / aea_n} B, emit adds ${per} B')
		if r > 0 && per < best {
			best = per
		}
	}
	// the journals' own growth (directory, map and frame doublings) falls in the same round of
	// both; 64 B covers emit's verdict note
	assert best <= 64, 'emit allocates ${best} B an append past the journal append'
	mut heads := []string{}
	for j in [je, jp] {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(audit_default_stream)]) or { panic('head') }
		txt := render_canonical(h)
		assert txt.contains('sha2-256:') && txt.contains('${4 * aea_n}'), txt
		heads << txt.all_after('sha2-256:')[..64]
	}
	assert heads[0] == heads[1], 'the chains differ: ${heads}'
}
