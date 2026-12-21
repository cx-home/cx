// vtest retry: 0
@[has_globals]
module store

// journal_run_seal_rotation_125_test.v — https://github.com/cx-home/v/issues/125 V8: a run
// blob written through does not decide the log's rotation. The log is due once its objects
// or bytes reach their bound; on a group-commit leader an adopting flush's append is
// published after the adoption has let the sealed runs go (runs_sealed_prefix), so the
// bound was read without them. V8's first cut read it at each blob, before they went: the
// log was due one background seal early, the adopting flush ran a foreground seal at once,
// and the journal row's log rotated elsewhere (store_close_seal_peak_154, 768,000 records:
// no sealed run left in the log at the close). The adopting append is green at 8df6e2f2
// (before V8) as it stands here.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const jsr_page = 1024

fn jsr_fill(j cx.Node, from int, n int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('barrier'))])
	for p := from; p < from + n; p += jsr_page {
		mut evs := []cx.Node{cap: jsr_page}
		for i in p .. p + jsr_page {
			evs << (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${i}]]]') or {
				panic('parse')
			}).elements[0]
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
			panic('append-all ${p}')
		}
		assert !is_err_value(r), 'append-all ${p}: ${render_canonical(r)}'
	}
}

fn test_a_blob_written_through_does_not_decide_the_rotation_125() {
	root := os.join_path(os.temp_dir(), 'cx_jrun_rotation125_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case starts
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/s'),
		cx.mk_string('tenant-1')]) or { panic('open') }
	n := 4 * jrun_max_frames
	jsr_fill(j, 1, n)
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	ms.obj_pack.leadio_settle() or { panic(err) }
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	jrun_seal_bg_wait(ms)
	// the bound is one object away: the first blob the adoption puts reaches it
	ms.obj_pack.set_active_seal(ms.obj_pack.active_count() + 1)
	assert !ms.obj_pack.seal_is_due()
	bg := g_jrun_bg_seals
	fg := g_jrun_seals
	jsr_fill(j, n + 1, jsr_page)
	adopted := g_jrun_bg_seals - bg
	sealed := g_jrun_seals - fg
	due := ms.obj_pack.seal_is_due()
	left := ms.obj_pack.run_count()
	ms.obj_pack.leadio_settle() or { panic(err) }
	after := ms.obj_pack.seal_is_due()
	eprintln('seal-rotation 125: adopted ${adopted}, foreground seals in the adopting append ${sealed}, runs left ${left}, due at its return ${due}, after its append is published ${after}')
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	assert adopted == 1
	assert sealed == 0, 'the adopting append ran ${sealed} foreground seals: a blob made the log due before the adoption let its runs go'
	assert !due, 'the log was due before the adopting append was published'
	assert after, 'the adopting append, published, did not make the log due (its bound is passed)'
}
