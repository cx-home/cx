module store

// audit_emit_head_c1_213_test.v — https://github.com/cx-home/cx-platform-store/issues/213 C1
// (DESIGN-213, piece P5): an `audit:emit` of the issue's record on a file:// journal at
// `durability: background` reads its stream's head ONCE (the profile: jrn_refresh_head_err from
// jrn_spec_head and again from jrn_append_as, 3.8 % + 3.9 % of the appending thread), from the open
// journal when no other handle moved the stream, and joins no alias key string (the joins under
// jrn_refresh_head_in, jrn_head_alias_s, jrn_spec_head, jrn_entry_alias_s, jrn_adapter_decl_target:
// 5.8 %) — the keys are kept on the open stream.
// Red: the meter's head refreshes and key joins over 1,000 emits. Green: at most one refresh an
// emit and no join. A second handle's append between two emits is still seen (the chain goes on
// from it): the second test.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const c1_n = 1000

fn c1_dir(tag string) string {
	return os.join_path(os.temp_dir(), 'cx-c1213-${tag}-${os.getpid()}')
}

fn c1_open(dir string) cx.Node {
	caps_set_all()
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string('background')),
		cx.mk_entry('flush-interval-ms', cx.mk_string('10'))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${dir}'),
		cx.mk_string('tenant-17'), opts]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

// the connector's kept bus-publish row, as the issue's program builds it
fn c1_rec(i int) cx.Node {
	return (cx.parse("[audit module='connector' action=:outbound actor='principal:bus-operator' authority='binding:order-events/tenant-17' subject='cx.orders.*' decision=:announced at='2026-12-16T04:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000000:06}Z' [detail [outbound gateway='order-events' verb='order-events/publish-order' attempts=1]]]") or {
		panic('parse audit')
	}).elements[0]
}

fn c1_seq(r cx.Node) int {
	assert r.is_element(), render_canonical(r)
	for a in r.element().attrs {
		if a.name == 'seq' {
			return cx.scalar_value_str_public(a.value).int()
		}
	}
	panic('no seq: ${render_canonical(r)}')
}

fn test_an_emit_reads_its_head_once_and_joins_no_key_c1_213() {
	dir := c1_dir('meter')
	os.rmdir_all(dir) or {}
	j := c1_open(dir)
	b := audit_bind_install([j, cx.mk_string('tenant-17'), cx.mk_string('cx:audit')])
	assert !is_err_value(b), render_canonical(b)
	mut recs := []cx.Node{cap: c1_n + 50}
	for i in 0 .. c1_n + 50 {
		recs << c1_rec(i)
	}
	for i in 0 .. 50 {
		r := audit_emit_bound_fast([recs[i]])
		assert r.is_element() && r.element().name == 'audit-receipt', render_canonical(r)
	}
	mut lists := [][]cx.Node{cap: c1_n}
	for i in 50 .. c1_n + 50 {
		lists << [recs[i]]
	}
	g_213c1_refresh = 0
	g_213c1_join = 0
	g_213c1_meter = true
	for l in lists {
		r := audit_emit_bound_fast(l)
		if !r.is_element() || r.element().name != 'audit-receipt' {
			g_213c1_meter = false
			panic(render_canonical(r))
		}
	}
	g_213c1_meter = false
	refresh := g_213c1_refresh
	joins := g_213c1_join
	head := render_canonical(journal_stdlib_builtin('journal-head', [j, cx.mk_string('cx:audit')]) or {
		panic('head')
	})
	audit_bind_release()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	println('C1-213 meter: ${refresh} head refreshes, ${joins} key joins in ${c1_n} emits (${f64(refresh) / c1_n:.2f} / ${f64(joins) / c1_n:.2f} an emit); head ${head}')
	assert head.contains('seq=${c1_n + 50}'), head
	assert refresh <= c1_n, '${refresh} head refreshes in ${c1_n} emits: more than one an emit'
	assert joins == 0, '${joins} alias key strings joined in ${c1_n} emits'
}

// a second handle on the same root appends to the audit stream between two emits of the bound
// handle: the next emit chains on from that append (its seq follows it), whichever handle wrote it
fn test_a_second_handles_append_between_two_emits_is_seen_c1_213() {
	dir := c1_dir('two')
	os.rmdir_all(dir) or {}
	j := c1_open(dir)
	j2 := c1_open(dir)
	b := audit_bind_install([j, cx.mk_string('tenant-17'), cx.mk_string('cx:audit')])
	assert !is_err_value(b), render_canonical(b)
	at2 := cx.mk_map([cx.mk_entry('actor', cx.mk_string('principal:bus-operator')),
		cx.mk_entry('authority', cx.mk_string('binding:order-events/tenant-17')),
		cx.mk_entry('stream', cx.mk_string('cx:audit'))])
	mut want := 0
	for i in 0 .. 60 {
		r := audit_emit_bound_fast([c1_rec(i)])
		assert r.is_element() && r.element().name == 'audit-receipt', render_canonical(r)
		want++
		assert c1_seq(r) == want, 'emit ${i}: seq ${c1_seq(r)}, the chain is at ${want}'
		if i % 3 == 1 {
			// the other handle's append: the reserved stream's privileged path, as emit's own
			r2 := jrn_append_privileged_x([j2, c1_rec(1000 + i), at2, cx.mk_empty_map()],
				true) or { panic('second handle append') }
			assert !is_err_value(r2), render_canonical(r2)
			want++
			assert c1_seq(r2) == want, 'the second handle append ${i}: seq ${c1_seq(r2)}, the chain is at ${want}'
		}
	}
	// verified on the emitting handle, whose head is the stream's (the other's cache stays at its own
	// last append until its next op reads the head: the same with C1 off)
	vr := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([cx.mk_entry('stream', cx.mk_string('cx:audit'))])]) or {
		cx.mk_null()
	}
	head := render_canonical(journal_stdlib_builtin('journal-head', [j, cx.mk_string('cx:audit')]) or {
		panic('head')
	})
	audit_bind_release()
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	println('C1-213 two handles: ${want} appends, head ${head}, verify ${render_canonical(vr)}')
	assert head.contains('seq=${want}'), head
	assert !is_err_value(vr) && render_canonical(vr).contains('valid=true')
		&& render_canonical(vr).contains('checked-to=${want}'), render_canonical(vr)
}

const c1_tn = 2400

fn c1_append(j cx.Node, w int, i int) int {
	ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:w${w}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('shared'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${w}/${i}') }
	if is_err_value(r) {
		panic('append ${w}/${i}: ${render_canonical(r)}')
	}
	return c1_seq(r)
}

// cx-platform-store#213 C1 (design-store213c 22:49): two handles on one file:// root, one thread each,
// append ${c1_tn} entries apiece to the SAME laned stream at once. With C1 a loaded stream's speculation
// reads the handle's own head, so most speculations of one handle are behind the other's appends: the
// hold's one durable head read (under the store's op-lock, which every append on the root takes for its
// whole hold) and the laned commit's seq + prev-hash check are what keep one chain. Reopened: the chain
// verifies, no seq is answered twice, every seq 1..2n holds one of the 2n payloads.
fn test_two_handles_two_threads_one_stream_keep_one_chain_c1_213() {
	dir := c1_dir('threads')
	os.rmdir_all(dir) or {}
	caps_set_all()
	g_jrn_run_lane = true
	ja := c1_open(dir)
	jb := c1_open(dir)
	// both handles load the stream before the race (a speculation on a loaded stream is C1's path)
	c1_append(ja, 0, 0)
	c1_append(jb, 1, 0)
	work := fn (j cx.Node, w int) []int {
		mut mine := []int{cap: c1_tn}
		for i in 1 .. c1_tn + 1 {
			mine << c1_append(j, w, i)
		}
		return mine
	}
	ta := spawn work(ja, 0)
	tb := spawn work(jb, 1)
	mut seqs := ta.wait()
	seqs << tb.wait()
	total := 2 * c1_tn + 2
	journal_stdlib_builtin('journal-close', [jb]) or { cx.mk_null() }
	journal_stdlib_builtin('journal-close', [ja]) or { cx.mk_null() }
	mut seen := map[int]bool{}
	mut dup := 0
	for q in seqs {
		if q in seen {
			dup++
		}
		seen[q] = true
	}
	jr := c1_open(dir)
	vr := journal_stdlib_builtin('journal-verify', [jr, cx.mk_map([cx.mk_entry('stream', cx.mk_string('shared'))])]) or {
		cx.mk_null()
	}
	head := render_canonical(journal_stdlib_builtin('journal-head', [jr, cx.mk_string('shared')]) or {
		panic('head')
	})
	jj, _, jok := jrn_get_open(jr)
	assert jok
	sid := jj.store_id
	mut pays := map[string]int{}
	mut missing := 0
	for s in 1 .. total + 1 {
		p, _ := jrn_run_payload_at(sid, 'tenant-17', 'shared', s) or {
			missing++
			continue
		}
		pays[p]++
	}
	journal_stdlib_builtin('journal-close', [jr]) or { cx.mk_null() }
	os.rmdir_all(dir) or {}
	println('C1-213 two threads: ${seqs.len} receipts, ${dup} seq answered twice, ${seen.len} distinct; reopened head ${head.all_before('[event')}; ${pays.len} distinct payloads of ${total}, ${missing} seq unread; verify ${render_canonical(vr)}')
	assert dup == 0, '${dup} seq answered to two appends (the chain forked)'
	assert head.contains('seq=${total} '), 'reopened head: ${head}'
	assert !is_err_value(vr) && render_canonical(vr).contains('valid=true')
		&& render_canonical(vr).contains('checked-to=${total}'), 'verify: ${render_canonical(vr)}'
	assert missing == 0, '${missing} seq hold no payload'
	assert pays.len == total, '${pays.len} distinct payloads of ${total}'
}
