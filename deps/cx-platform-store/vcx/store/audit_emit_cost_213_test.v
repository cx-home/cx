module store

// audit_emit_cost_213_test.v — https://github.com/cx-home/cx-platform-store/issues/213: what one
// `audit:emit` of the connector's row costs on a file:// journal at `durability: background`, in the
// native call that makes the append (audit_emit_bound_fast).
// (1) its payload is written by the direct writer (journal_run_pay.v): its `subject='cx.orders.*'`
//     and its `at='…Z'` sent every record to the node lane, which walks it three times and hashes it
//     with a scalar SHA-256 (red: one node-lane hash an emit; green: the writer's own check, one in 256);
// (2) its entry is hashed by the kept writer, as a mem:// append's is, not over a node built for it;
// (3) the bytes it allocates on the emitting thread.
// The log's bytes do not move: the same records through the old paths (g_jrn_run_exp bits 4 and 8)
// end on the same chain head, payload for payload.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const aec_n = 400

// aec_bar — bytes an emit allocates on its own thread (8,525 before, 4,441 after; a debug build)
const aec_bar = 4000

fn aec_dir(tag string) string {
	return os.join_path(os.temp_dir(), 'cx-aec213-${tag}-${os.getpid()}')
}

fn aec_open(tag string) cx.Node {
	caps_set_all()
	dir := aec_dir(tag)
	os.rmdir_all(dir) or {}
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string('background')),
		cx.mk_entry('flush-interval-ms', cx.mk_string('10'))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${dir}'),
		cx.mk_string('tenant-17'), opts]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

// the connector's kept bus-publish row, as the issue's program builds it
fn aec_rec(i int) cx.Node {
	return (cx.parse("[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='2026-12-16T04:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000000:06}Z' [detail [outbound gateway='order-events' verb='order-events/publish-order' attempts=1]]]") or {
		panic('parse audit')
	}).elements[0]
}

struct AecRun {
	per    i64
	hashes u64
	head   string
	pays   []string
}

fn aec_run(tag string, exp int) AecRun {
	was := g_jrn_run_exp
	g_jrn_run_exp = was | exp
	defer {
		g_jrn_run_exp = was
	}
	j := aec_open(tag)
	b := audit_bind_install([j, cx.mk_string('tenant-17'), cx.mk_string('cx:audit')])
	assert !is_err_value(b), render_canonical(b)
	mut recs := []cx.Node{cap: aec_n + 50}
	for i in 0 .. aec_n + 50 {
		recs << aec_rec(i)
	}
	for i in 0 .. 50 {
		r := audit_emit_bound_fast([recs[i]])
		assert r.is_element() && r.element().name == 'audit-receipt', render_canonical(r)
	}
	mut lists := [][]cx.Node{cap: aec_n}
	for i in 50 .. aec_n + 50 {
		lists << [recs[i]]
	}
	h0 := g_jrn_run_hashdoc_n
	a0 := gc_thread_allocated()
	for l in lists {
		r := audit_emit_bound_fast(l)
		if !r.is_element() || r.element().name != 'audit-receipt' {
			panic(render_canonical(r))
		}
	}
	a1 := gc_thread_allocated()
	h1 := g_jrn_run_hashdoc_n
	sid := jrn_handle_store(j)
	mut pays := []string{cap: aec_n + 50}
	for s in 1 .. aec_n + 51 {
		p, a := jrn_run_payload_at(sid, 'tenant-17', 'cx:audit', s) or {
			panic('no laned frame ${s}')
		}
		assert a == jrn_run_payload_addr(p)
		pays << p
	}
	head := render_canonical(journal_stdlib_builtin('journal-head', [j, cx.mk_string('cx:audit')]) or {
		panic('head')
	})
	audit_bind_release()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	os.rmdir_all(aec_dir(tag)) or {}
	return AecRun{
		per:    i64(a1 - a0) / aec_n
		hashes: h1 - h0
		head:   head.all_after('sha2-256:')[..64]
		pays:   pays
	}
}

fn jrn_handle_store(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

fn test_an_emit_is_hashed_by_the_direct_writers_213() {
	new := aec_run('new', 0)
	old := aec_run('old', 12)
	println('audit-emit-cost 213: ${new.per} B an emit, ${new.hashes} node-lane hashes in ${aec_n} (the old paths: ${old.per} B, ${old.hashes})')
	assert new.pays == old.pays, 'a payload moved'
	assert new.head == old.head, 'the chain moved: ${new.head} against ${old.head}'
	assert new.hashes <= 2 + aec_n / 256, '${new.hashes} of ${aec_n} emits hashed their record over the node lane'
	assert new.per <= aec_bar, '${new.per} B an emit, over ${aec_bar}'
}
