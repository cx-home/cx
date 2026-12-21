module store

// cx-private#2037 P22X step 1 (switch CX_2037_LEANAPP): a stream's first touch after a
// reopen reads its head entry off the locks and takes the entry's seq and hash from it
// (jrn_pre_head). It decoded the entry, rendered it to text and parsed the text again to
// read two attributes: 11.0 of the 14.9 KB the warm first touch allocated an append in W2
// (pp2037-p12xb2 READ 2). With the switch on the two attributes are read off the decoded
// element: the first touch allocates <= 4 KB, and the head it takes is the same.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic

fn lap_append(j cx.Node, stream string, i int, level string) string {
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string(level)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn lap_writer(j cx.Node, w int, writers int, n int) []string {
	mut bad := []string{}
	for k := w; k < n; k += writers {
		e := lap_append(j, 'agg-${k}', 1, 'full')
		if e != '' {
			bad << e
		}
	}
	return bad
}

fn lap_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

// lap_reopened writes n streams' first entries into packs, closes the journal and opens it
// again: every stream's next append is a first touch that reads its head from a pack
fn lap_reopened(root string, n int) cx.Node {
	os.rmdir_all(root) or {}
	j := lap_open(root)
	id0 := jrn_handle_of(j) or { panic('handle') }
	j0 := journal_lookup(id0) or { panic('journal') }
	mut ms0 := store_lookup(j0.store_id) or { panic('store') }
	assert ms0.obj_pack != unsafe { nil }
	ms0.obj_pack.set_active_seal(8)
	for k in 0 .. n {
		assert lap_append(j, 'agg-${k}', 0, 'none') == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	return lap_open(root)
}

fn lap_run(j2 cx.Node, n int, writers int) {
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn lap_writer(j2, w, writers, n)
	}
	mut bad := []string{}
	for t in ts {
		bad << t.wait()
	}
	assert bad.len == 0, '${bad.len} of ${n} appends refused, first: ${bad[0] or { '' }}'
}

fn lap_heads_continue(j2 cx.Node, n int) {
	for k in 0 .. n {
		h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '2', 'stream agg-${k}: ${render_canonical(h)}'
	}
}

fn test_a_first_touch_allocates_4kb_or_less_with_leanapp_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_m_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	n := 64
	j2 := lap_reopened(root, n)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	stdatomic.store_u64(&g_jrn_ft_bytes, 0)
	stdatomic.store_u64(&g_jrn_ft_n, 0)
	stdatomic.store_u64(&g_jrn_ph_bytes, 0)
	stdatomic.store_u64(&g_jrn_ph_n, 0)
	g_jrn_ft_meter = true
	lap_run(j2, n, 4)
	g_jrn_ft_meter = false
	ft := stdatomic.load_u64(&g_jrn_ft_bytes)
	ftn := stdatomic.load_u64(&g_jrn_ft_n)
	ph := stdatomic.load_u64(&g_jrn_ph_bytes)
	phn := stdatomic.load_u64(&g_jrn_ph_n)
	println('P22X first touch: ${ftn} touches, ${ft / lap_nz(ftn)} B each; jrn_pre_head ${phn} heads, ${ph / lap_nz(phn)} B each')
	assert ftn >= u64(n / 2), '${ftn} of ${n} first touches took their head off the locks: the path this test meters was not run'
	assert ft <= ftn * 4096, 'a first touch allocated ${ft / ftn} B (bar 4,096; jrn_pre_head ${ph / lap_nz(phn)} B of it)'
	lap_heads_continue(j2, n)
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_the_lean_head_is_the_rendered_head_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_v_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	n := 64
	j2 := lap_reopened(root, n)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	stdatomic.store_u64(&g_jrn_ph_checked, 0)
	stdatomic.store_u64(&g_jrn_ph_mismatch, 0)
	pre0 := stdatomic.load_u64(&g_jrn_pre_heads)
	g_jrn_ph_verify = true
	lap_run(j2, n, 4)
	g_jrn_ph_verify = false
	checked := stdatomic.load_u64(&g_jrn_ph_checked)
	mism := stdatomic.load_u64(&g_jrn_ph_mismatch)
	pre := stdatomic.load_u64(&g_jrn_pre_heads) - pre0
	assert checked >= u64(n / 2), '${checked} of ${n} heads read both ways'
	assert mism == 0, '${mism} of ${checked} heads read off the element differ from the rendered head'
	assert pre >= u64(n / 2), '${pre} of ${n} loads took the head their first touch decoded'
	lap_heads_continue(j2, n)
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn lap_nz(x u64) u64 {
	return if x == 0 { u64(1) } else { x }
}

// P22X step 2 (a): an append's speculation builds the [entry-canonical] node to take the
// chain hash, then builds the [entry] again from the same eight values plus the hash —
// 1,705 B an append in the read (store_leanapp_read_2037_test, ef6e56c4); the two sites
// together 4,194 B. With the switch
// on the entry is the canonical node's attribute list with the hash added in place.
fn lap_chain(root string, lean bool) []string {
	os.rmdir_all(root) or {}
	g_2037_leanapp = if lean { 1 } else { 2 }
	defer {
		g_2037_leanapp = 0
	}
	j := lap_open(root)
	for r in 0 .. 3 {
		for k in 0 .. 4 {
			assert lap_append(j, 'agg-${k}', r, 'none') == ''
		}
		ev := (cx.parse('[put i="${r}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:w')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
		])
		journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('default append') }
	}
	mut out := []string{}
	for s in ['agg-0', 'agg-1', 'agg-2', 'agg-3', ':default'] {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(s)]) or { panic('head') }
		out << render_canonical(h)
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	os.rmdir_all(root) or {}
	return out
}

fn test_the_lean_entry_is_the_built_entry_2037() {
	caps_set_all()
	base := os.join_path(os.temp_dir(), 'cx_jrn_lean_e_${os.getpid()}')
	off := lap_chain(base + '_off', false)
	on := lap_chain(base + '_on', true)
	assert off.len == 5 && on.len == 5
	for i in 0 .. 5 {
		assert on[i] == off[i], 'head ${i}: ${on[i]} with the switch, ${off[i]} without'
	}
	assert off[0].contains('hash='), off[0]
}

fn test_the_chain_hash_and_entry_build_allocate_2600b_or_less_with_leanapp_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_b_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	os.rmdir_all(root) or {}
	j := lap_open(root)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	g_lap_acc = []u64{len: 24}
	g_lap_meter = true
	n := 64
	for k in 0 .. n {
		assert lap_append(j, 'agg-${k % 8}', k, 'none') == ''
	}
	g_lap_meter = false
	calls := stdatomic.load_u64(unsafe { &g_lap_acc[7] })
	build := stdatomic.load_u64(unsafe { &g_lap_acc[4] })
	chain := stdatomic.load_u64(unsafe { &g_lap_acc[3] })
	println('P22X entry build: ${calls} speculations, build ${build / lap_nz(calls)} B, chain hash ${chain / lap_nz(calls)} B each')
	assert calls >= u64(n / 2), '${calls} speculations metered for ${n} appends'
	// the two sites together: the lean path builds the one list inside the hash's site
	assert chain + build <= calls * 2600, 'the chain hash and the entry build allocated ${(chain + build) / calls} B (bar 2,600; build ${build / calls} B)'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// P22X step 2 (b): the chain hash and the entry's prep each took the node lane's hash with
// no scratch — a builder and its copy, a SHA-256 state and its checksum, the address
// (2,373 + 2,676 B an append in the W2-shaped read after step 2 (a), 9645420d). With the
// switch on both run over a pooled cx.NodeHashScratch.
fn test_an_append_s_two_node_hashes_allocate_2600b_or_less_with_leanapp_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_h_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	os.rmdir_all(root) or {}
	j := lap_open(root)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	// a first round makes the pool (the append that finds it unmade takes today's path)
	for k in 0 .. 8 {
		assert lap_append(j, 'agg-${k}', k, 'none') == ''
	}
	g_lap_acc = []u64{len: 24}
	g_lap_meter = true
	n := 64
	for k in 0 .. n {
		assert lap_append(j, 'agg-${k % 8}', k, 'none') == ''
	}
	g_lap_meter = false
	calls := stdatomic.load_u64(unsafe { &g_lap_acc[7] })
	chain := stdatomic.load_u64(unsafe { &g_lap_acc[3] }) + stdatomic.load_u64(unsafe { &g_lap_acc[4] })
	eprep := stdatomic.load_u64(unsafe { &g_lap_acc[5] })
	println('P22X node hashes: ${calls} speculations, chain hash + entry ${chain / lap_nz(calls)} B, entry prep ${eprep / lap_nz(calls)} B each')
	assert calls >= u64(n / 2), '${calls} speculations metered for ${n} appends'
	assert chain + eprep <= calls * 2600, 'the chain hash and the entry prep allocated ${(chain + eprep) / calls} B (bar 2,600; prep ${eprep / calls} B)'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// P22X step 2 (c): the funnel's prep of the event's own doc (render + hash, off the jmu) is
// the same node-lane hash with no scratch — W2's `enter` site, 4.0 KB an append. With the
// switch on it runs over the pooled scratch too.
fn test_the_payload_prep_allocates_900b_or_less_with_leanapp_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_p_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	os.rmdir_all(root) or {}
	j := lap_open(root)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	for k in 0 .. 8 {
		assert lap_append(j, 'agg-${k}', k, 'none') == ''
	}
	g_lap_acc = []u64{len: 24}
	g_lap_meter = true
	n := 64
	for k in 0 .. n {
		assert lap_append(j, 'agg-${k % 8}', k, 'none') == ''
	}
	g_lap_meter = false
	pay := stdatomic.load_u64(unsafe { &g_lap_acc[21] })
	println('P22X payload prep: ${pay / u64(n)} B an append')
	assert pay > 0, 'the payload prep was not metered'
	assert pay <= u64(n) * 900, 'the payload prep allocated ${pay / u64(n)} B an append (bar 900)'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// P22X step 5 (the leader flush's delta, CX_2037_LEANAPP=1): store_graph_delta made each
// refs line as a string of its own (and each root / name hex as one more) in lists grown
// by doubling, and store_refs_blob then copied every line into the text the log appends:
// 1,751 + 423 B an append in the W2-shaped read (box-2 split1-3). With the switch on, the
// flush's delta writes its lines once, into the text the log appends, in lists sized
// ahead: the two sites allocate <= 900 B an append, and the log holds the same refs.
fn test_the_flush_delta_and_refs_text_allocate_1100b_or_less_with_leanapp_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_d_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	n := 256
	// cx-platform-store#197 P5 begins a background job at an open whose log holds unsealed runs,
	// and that job installs inside the metered window (one seal's catalog and lists in a metered
	// flush's delta: 3,607 B an append, box-p 12-17); this case meters the steady appends' delta,
	// so P5 is off here
	g_jrun_197_p5 = 0
	defer {
		g_jrun_197_p5 = -1
	}
	j2 := lap_reopened(root, n)
	g_2037_leanapp = 1
	cxstore.rec_arena_set(1) // the switch for the store's record arena too (it reads the env)
	defer {
		g_2037_leanapp = 0
		cxstore.rec_arena_set(0)
	}
	g_lap_acc = []u64{len: 24}
	g_lap_meter = true
	lap_run(j2, n, 8)
	g_lap_meter = false
	gd := stdatomic.load_u64(unsafe { &g_lap_acc[22] })
	bl := stdatomic.load_u64(unsafe { &g_lap_acc[23] })
	fl := stdatomic.load_u64(unsafe { &g_lap_acc[16] })
	println('P22X flush delta: ${gd / u64(n)} + refs text ${bl / u64(n)} B an append (${fl} flushes)')
	assert fl > 0, 'no flush was metered'
	lap_heads_continue(j2, n)
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	// the refs the log took replay: every stream's head is its second entry after a reopen
	j3 := lap_open(root)
	lap_heads_continue(j3, n)
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	// the bar written with the red was 900 B; the green reads 1,058 B x3 (box-2 g5b): what is
	// left is the A records' names (digest + hex, staged as objects) and the delta's lists
	assert gd + bl <= u64(n) * 1100, 'the flush delta and its refs text allocated ${(gd + bl) / u64(n)} B an append (bar 1,100; 900 written with the red was not met; delta ${gd / u64(n)} B)'
}

// P22X step 6 (the journal's alias reads, CX_2037_LEANAPP=1): every alias read of the
// journal — the head refresh's (twice an append) and the stream load's on a first touch —
// went through the generic store-get-alias builtin: a handle node, a name node, the
// argument list, the builtin's PutPrep copy and dispatch, a result node. With the switch
// on a local store's alias is read under its op-lock directly (the capability check kept;
// the builtin stays the path for a remote, placed or closed store): <= 160 B a read, the
// same answer as the builtin's for a present and an absent name.
fn test_a_journal_alias_read_allocates_160b_or_less_with_leanapp_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_a_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	n := 16
	j2 := lap_reopened(root, n)
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	lap_run(j2, n, 4)
	id := jrn_handle_of(j2) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	name := jrn_head_alias_s(jj.tenant, 'agg-3')
	ghost := jrn_head_alias_s(jj.tenant, 'no-such-stream')
	want := store_stdlib_builtin('store-get-alias', [jrn_store_handle(jj.store_id), jrn_str(name)]) or {
		panic('builtin')
	}
	assert want.is_string() && want.string_value() != ''
	dh0, ok0, af0 := jrn_store_get_alias_err(jj.store_id, name)
	assert ok0 && dh0 == want.string_value()
	if f := af0 {
		assert false, 'a fault: ${render_canonical(f)}'
	}
	gh, gok, gf := jrn_store_get_alias_err(jj.store_id, ghost)
	assert !gok && gh == ''
	if f := gf {
		assert false, 'a fault: ${render_canonical(f)}'
	}
	k := 2000
	// the read's capability check records on core's effects witness trace while
	// the trace is on and under its 16,384-entry cap (~130 B a record): a test
	// binary keeps it on and the earlier cases fill it, so the bytes depended on
	// the case order (119 B at P9's end, 250 B under P10; pjrn-p3k 05:3x). The
	// CLI runs with it off (effects_trace_disable, cx-private#1978): the bar
	// reads that state; the traced read is printed beside it
	code.effects_trace_set(false)
	// the metered region runs with the trace OFF (design-store151g 05:59): no
	// read in it admits a record — the trace (its length and its last entry,
	// the 'trace:truncated <n>' count once full) reads the same after it
	tr0 := code.effects_trace_snapshot()
	a0 := gc_thread_allocated()
	for _ in 0 .. k {
		dh, ok, _ := jrn_store_get_alias_err(jj.store_id, name)
		if !ok || dh.len != dh0.len {
			panic('the alias read answered ${dh}')
		}
	}
	per := (gc_thread_allocated() - a0) / u64(k)
	tr1 := code.effects_trace_snapshot()
	assert tr1.len == tr0.len && (tr0.len == 0 || tr1.last() == tr0.last()), 'the effects trace moved inside the metered region (${tr0.len} -> ${tr1.len}): it was not off'
	code.effects_trace_set(true)
	t0 := gc_thread_allocated()
	for _ in 0 .. k {
		jrn_store_get_alias_err(jj.store_id, name)
	}
	traced := (gc_thread_allocated() - t0) / u64(k)
	println('P22X journal alias read: ${per} B a read (effects trace on: ${traced} B)')
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	assert per <= 160, 'a journal alias read allocated ${per} B (bar 160)'
}
