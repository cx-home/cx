module store

// cx-private#2037 P22X step 2 READ: the bytes an append's speculation (jrn_spec_rest) and
// the leader's flush (store_cxpack_flush_at) allocate, by sub-site, per append — the two
// next sites of W2's table by size (cr_flush 13.3 KB, spec_rest 8.6 KB; pp2037-p12xb2).
// Prints one line; asserts only that the metered paths ran.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

fn lrd_append(j cx.Node, stream string, i int) string {
	ev := (cx.parse('[put i="${i}" who="agg"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn lrd_writer(j cx.Node, w int, writers int, streams int, rounds int) []string {
	mut bad := []string{}
	for r in 0 .. rounds {
		for k := w; k < streams; k += writers {
			e := lrd_append(j, 'agg-${k}', r + 1)
			if e != '' {
				bad << e
			}
		}
	}
	return bad
}

fn test_read_spec_rest_and_flush_bytes_by_site_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_r_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	streams := 512
	writers := 8
	rounds := 1
	j0 := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	// W2's shape: every append is a stream's first touch after a reopen, its head in a pack
	id0 := jrn_handle_of(j0) or { panic('handle') }
	jj0 := journal_lookup(id0) or { panic('journal') }
	mut ms0 := store_lookup(jj0.store_id) or { panic('store') }
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. streams {
		assert lrd_append(j0, 'agg-${k}', 0) == ''
	}
	journal_stdlib_builtin('journal-close', [j0]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	g_lap_acc = []u64{len: 24}
	stdatomic.store_u64(&g_jrn_ft_bytes, 0)
	stdatomic.store_u64(&g_jrn_ft_n, 0)
	g_jrn_ft_meter = true
	g_lap_meter = true
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn lrd_writer(j, w, writers, streams, rounds)
	}
	mut bad := []string{}
	for t in ts {
		bad << t.wait()
	}
	g_jrn_ft_meter = false
	g_lap_meter = false
	assert bad.len == 0, '${bad.len} appends refused, first: ${bad[0] or { '' }}'
	n := u64(streams * rounds)
	mut a := []u64{len: 24}
	for i in 0 .. 24 {
		a[i] = stdatomic.load_u64(unsafe { &g_lap_acc[i] })
	}
	names := ['s_lin', 's_pay', 's_ts', 's_chain', 's_build', 's_eprep', 's_cpre', 's_calls',
		'f_head', 'f_delta', 'f_lin', 'f_write', 'f_seal', 'f_segman', 'f_commit', 'f_tail',
		'f_flushes', 'h_fault', 'h_memo', 'h_declw', 'h_refresh']
	mut line := 'P22X READ appends=${n} leanapp=${leanapp_on()} spec-calls=${a[7]} flushes=${a[16]} first-touches=${stdatomic.load_u64(&g_jrn_ft_n)} ft=${stdatomic.load_u64(&g_jrn_ft_bytes) / n}'
	mut spec := u64(0)
	mut fl := u64(0)
	for i in 0 .. 21 {
		if i == 7 || i == 16 {
			continue
		}
		line += ' ${names[i]}=${a[i] / n}'
		if i < 7 {
			spec += a[i]
		} else if i < 16 {
			fl += a[i]
		}
	}
	// the flush's split sites: f_gdelta (store_graph_delta; f_delta is then the name
	// staging alone) and f_blob (store_refs_blob; f_write is then the log append alone)
	line += ' f_gdelta=${a[22] / n} f_blob=${a[23] / n}'
	fl += a[22] + a[23]
	println(line + ' spec_rest/append=${spec / n} flush/append=${fl / n} flush/flush=${fl / (if a[16] == 0 { u64(1) } else { a[16] })}')
	assert a[7] >= n / 2, 'the speculation ran ${a[7]} times for ${n} appends'
	assert a[16] > 0, 'no flush was metered'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
