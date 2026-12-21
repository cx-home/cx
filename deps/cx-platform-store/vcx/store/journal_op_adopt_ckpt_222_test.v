module store

// cx-platform-store#222 F1 (design-store222c): on a store at `background` the #197 P5 op-end
// adopt's flush takes a due refs checkpoint as a background job, never as the synchronous
// checkpoint (a manifest header written with a full device flush inside the op-lock hold:
// 11.8-15.8 ms, box-p ds222b/r2's hold watchdog). Red: the adopt's flush checkpoints on the
// reading thread (g_222_ckpt_inline +1, no job). Green: no synchronous checkpoint, one job;
// every record reads back after a reopen.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic
import time

const joc_page = 200

fn joc_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_op_adopt_ckpt222_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn joc_open(url string, durability string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string(durability))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t'), opts]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn joc_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn joc_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn joc_page_at(j cx.Node, from int, n int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	mut sb := []string{cap: n}
	for i in from .. from + n {
		sb << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]'
	}
	evs := (cx.parse(sb.join(' ')) or { panic('parse') }).elements
	assert evs.len == n
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn joc_every(j cx.Node, n int, what string) {
	jj, _, _ := jrn_get_open(j)
	for seq in 1 .. n + 1 {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: payload ${seq}')
		}
		assert p.contains('[id acct-${seq}]'), '${what}: payload ${seq}: ${p}'
	}
}

fn joc_reset() {
	g_jrun_seal_bytes = 0
	g_jrun_seal_first = 0
	g_jrun_197_p5 = -1
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	stdatomic.store_u64(&g_ckpt_gate, 0)
	g_jrn_run_lane = false
}

// joc_debt — a store closed with a held job: its records stay in the log for the next open's
// job (as journal_run_seal_steady_197's jss_debt); answers the records written
fn joc_debt(url string) int {
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	j := joc_open(url, 'background')
	ms := joc_ms(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut p := 0
	for jrun_bg_get(ms) == unsafe { nil } || p < 12 {
		assert p < 400, 'no job began'
		joc_page_at(j, 1 + p * joc_page, joc_page)
		p++
	}
	joc_close(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	time.sleep(300 * time.millisecond) // the let-go worker ends
	return p * joc_page
}

fn test_the_op_end_adopt_checkpoints_in_the_background_222() {
	root := joc_root('adopt')
	defer {
		joc_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	url := 'file://${root}/s'
	n := joc_debt(url)
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	j := joc_open(url, 'background')
	mut ms := joc_ms(j)
	assert jrun_bg_get(ms) != unsafe { nil }, 'the open began no job'
	jrun_seal_bg_wait(ms)
	// the adopt's flush finds the refs past their checkpoint floor; a checkpoint job it begins
	// waits at its start, so the test reads it in flight
	ms.refs_floor = 1
	stdatomic.store_u64(&g_ckpt_gate, 1)
	in0, jobs0, ad0, cp0 := g_222_ckpt_inline, g_222_ckpt_jobs, g_jrun_op_adopts, ms.compactions
	h := journal_stdlib_builtin('journal-head', [j]) or { panic('head') }
	assert !is_err_value(h), 'head ${render_canonical(h)}'
	inline := g_222_ckpt_inline - in0
	jobs := g_222_ckpt_jobs - jobs0
	eprintln('OP-ADOPT-CKPT-222: ${n} records; the read adopted ${g_jrun_op_adopts - ad0}; its flush: synchronous checkpoints ${inline}, checkpoint jobs ${jobs}, compactions ${ms.compactions - cp0}')
	assert g_jrun_op_adopts - ad0 == 1, 'the read did not adopt the finished job'
	assert inline == 0, 'the op-end adopt took a synchronous checkpoint on the reading thread'
	assert ms.compactions == cp0, 'the op-end adopt compacted on the reading thread'
	assert jobs == 1 && ms.ckpt_job != unsafe { nil }, 'the op-end adopt began no checkpoint job'
	stdatomic.store_u64(&g_ckpt_gate, 0)
	joc_close(j)
	j2 := joc_open(url, 'background')
	joc_every(j2, n, 'reopened')
	joc_close(j2)
}
