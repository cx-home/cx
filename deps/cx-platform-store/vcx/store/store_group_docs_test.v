module store

import code { is_err_value, mk_err, render_canonical }
import cx
import time

// store_group_docs_test.v — a group's documents (cx-platform-store#45;
// distributed_store.md §5.5 "A group's documents"): a put on a placed store
// is a journal append on stream `doc:` + the document's content address, a
// delete a `[doc-delete]` on the same stream, an alias an entry on `alias:`
// + its name; each voter applies them in log order to the group's document
// view, which is rebuilt from the journal when it is missing.
// The entries go through GroupServe.apply as the drainer applies them, on a
// mem:// journal, as store_group_txn_test.v does.

struct DvNull {}

fn (mut n DvNull) send(to u32, payload []u8) {}

@[heap]
struct DvDisk {
mut:
	data []u8
}

fn (mut d DvDisk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d DvDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d DvDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d DvDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d DvDisk) close() {}

struct DvRig {
mut:
	gs    &GroupServe = unsafe { nil }
	index u64
}

// a daemon voting in group g, which replicates tenant t on the daemon's store
fn dv_rig() DvRig {
	mut h := group_host_open_on(1, &DvDisk{}, GrpCfg{}, DvNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('mem://', '', '', false, true, map[string]string{})
	mut gs := &GroupServe{
		host: h
	}
	h.add_group_at('g', [u32(1)], 0, 0)
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return DvRig{
		gs: gs
	}
}

fn dv_doc(text string) cx.Node {
	d := cx.parse(text) or { panic('parse ${text}') }
	return d.elements[0]
}

// the address store-put-doc answers for the document (§5.5: the stream's name)
fn dv_addr(text string) string {
	h := store_open_impl('mem://', '', '', false, true, map[string]string{})
	r := store_stdlib_builtin('store-put-doc', [h, dv_doc(text)]) or { panic('put none') }
	assert !is_err_value(r), render_canonical(r)
	return r.string_value()
}

fn dv_append(stream string, event string) string {
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
		cx.mk_entry('authority', cx.mk_string('test')), cx.mk_entry('stream', cx.mk_string(stream))])
	return '[journal-append group=g tenant=t [event::bytes 0x${sxj_image(dv_doc(event))}] [attribution::bytes 0x${sxj_image(attr)}]]'
}

fn (mut r DvRig) apply(wall i64, text string) string {
	r.index++
	mut gs := r.gs
	return gs.apply('g', GrpEntry{
		term:  1
		index: r.index
		kind:  .data
		data:  grp_stamp_data(GrpHlc{ wall: wall }, text.bytes())
	})
}

fn (mut r DvRig) put(wall i64, doc string) string {
	return r.apply(wall, dv_append('doc:' + dv_addr(doc), '[doc-put ${doc}]'))
}

fn (mut r DvRig) del(wall i64, doc string) string {
	return r.apply(wall, dv_append('doc:' + dv_addr(doc), '[doc-delete]'))
}

fn (mut r DvRig) head(stream string) i64 {
	mut gs := r.gs
	return gs.stream_head('g', stream)
}

fn (mut r DvRig) view() cx.Node {
	mut gs := r.gs
	return gs.doc_view('g') or { panic(err) }
}

fn (mut r DvRig) docs() []string {
	l := store_stdlib_builtin('store-list-docs', [r.view()]) or { panic('list none') }
	assert !is_err_value(l), render_canonical(l)
	mut out := []string{}
	for it in l.element().items {
		out << it.string_value()
	}
	return out
}

fn (mut r DvRig) get(addr string) string {
	g := store_stdlib_builtin('store-get-doc', [r.view(), store_str(addr)]) or { return 'none' }
	return render_canonical(g)
}

fn (mut r DvRig) alias(name string) string {
	g := store_stdlib_builtin('store-get-alias', [r.view(), store_str(name)]) or { return 'none' }
	return render_canonical(g)
}

fn (mut r DvRig) stamp(addr string) i64 {
	mut gs := r.gs
	st := gs.doc_stamp('g', addr) or { return -1 }
	return st.wall
}

// the event of the stream's entry `seq`, as the journal holds it
fn (mut r DvRig) event(stream string, seq int) string {
	mut gs := r.gs
	mut gj := gs.journals['g'] or { panic('no g') }
	h := gj.attach() or { panic(err) }
	e := jrn_read([h, jrn_int(seq), jrn_str(stream)]) or { panic('read none') }
	assert !is_err_value(e), render_canonical(e)
	for c in e.element().items {
		if c.is_element() && c.element().name == 'event' && c.element().items.len > 0 {
			return render_canonical(c.element().items[0])
		}
	}
	return render_canonical(e)
}

fn dv_is_entry(res string, seq int) bool {
	return res.starts_with('[entry ') && res.contains('seq=${seq} ')
}

fn test_a_put_on_a_doc_stream_enters_the_groups_document_view_with_its_stamp() {
	mut r := dv_rig()
	d := '[order id=1 [item sku=a qty=2]]'
	a := dv_addr(d)
	res := r.put(1000, d)
	assert dv_is_entry(res, 1), res
	assert res.contains('stream=\'doc:${a}\''), res
	assert r.head('doc:' + a) == 1
	// the journal holds the put with the log entry's stamp (§5.5)
	assert r.event('doc:' + a, 1) == '[doc-put stamp=\'${GrpHlc{ wall: 1000 }.str()}\' ${render_canonical(dv_doc(d))}]'
	assert r.docs() == [a]
	assert r.get(a) == render_canonical(dv_doc(d))
	assert r.stamp(a) == 1000
}

fn test_a_repeat_put_appends_nothing_and_answers_the_first_entry() {
	mut r := dv_rig()
	d := '[order id=2]'
	a := dv_addr(d)
	first := r.put(1000, d)
	assert dv_is_entry(first, 1), first
	again := r.put(2000, d)
	assert again == first
	assert r.head('doc:' + a) == 1
	assert r.docs() == [a]
	assert r.stamp(a) == 1000
}

fn test_a_put_whose_stream_is_not_its_address_is_refused_and_appends_nothing() {
	mut r := dv_rig()
	d := '[order id=3]'
	other := dv_addr('[order id=4]')
	res := r.apply(1000, dv_append('doc:' + other, '[doc-put ${d}]'))
	assert res.contains('CXER5061'), res
	assert res.contains(dv_addr(d)), res
	assert r.head('doc:' + other) == 0
	assert r.docs() == []
	// an event that is not a put or a delete on a doc: stream refuses the same way
	bare := r.apply(1001, dv_append('doc:' + dv_addr(d), d))
	assert bare.contains('CXER5061'), bare
	assert r.head('doc:' + dv_addr(d)) == 0
	// a put of no document refuses
	empty := r.apply(1002, dv_append('doc:' + dv_addr(d), '[doc-put]'))
	assert empty.contains('CXER5061'), empty
	assert r.docs() == []
}

fn test_a_put_the_store_refuses_refuses_the_same_way_and_appends_nothing() {
	mut r := dv_rig()
	// store.md: a document carrying an [err] at any depth is refused (CXER0275)
	d := '[order id=8 [err code="cx-err:CXER0001" message="m"]]'
	a := cx.cx_text_hash(render_canonical(dv_doc(d))) or { panic(err) }
	res := r.apply(1000, dv_append('doc:' + a, '[doc-put ${d}]'))
	assert res.contains('CXER0275'), res
	assert r.head('doc:' + a) == 0
	assert r.docs() == []
	assert r.stamp(a) == -1
}

fn test_a_delete_removes_the_document_and_a_later_put_brings_it_back() {
	mut r := dv_rig()
	d := '[order id=5]'
	keep := '[order id=6]'
	a := dv_addr(d)
	b := dv_addr(keep)
	assert dv_is_entry(r.put(1000, d), 1)
	assert dv_is_entry(r.put(1100, keep), 1)
	del := r.del(1200, d)
	assert dv_is_entry(del, 2), del
	assert r.event('doc:' + a, 2) == '[doc-delete stamp=\'${GrpHlc{ wall: 1200 }.str()}\']'
	assert r.docs() == [b]
	assert r.get(a) == 'none' || r.get(a).contains('cx-err'), r.get(a)
	assert r.stamp(a) == -1
	// a delete of a document the view does not hold appends nothing: false
	assert r.del(1300, d) == 'false'
	assert r.head('doc:' + a) == 2
	assert r.del(1301, '[never put]') == 'false'
	assert r.head('doc:' + dv_addr('[never put]')) == 0
	// a put after the delete appends again, with its own stamp
	back := r.put(1400, d)
	assert dv_is_entry(back, 3), back
	assert r.docs() == [b, a]
	assert r.stamp(a) == 1400
	assert r.get(a) == render_canonical(dv_doc(d))
}

fn test_an_alias_entry_sets_and_removes_the_alias_in_the_view() {
	mut r := dv_rig()
	d := '[order id=7]'
	a := dv_addr(d)
	assert dv_is_entry(r.put(1000, d), 1)
	set := r.apply(1100, dv_append('alias:latest', '[alias-set target=${a}]'))
	assert dv_is_entry(set, 1), set
	assert r.alias('latest') == render_canonical(store_str(a))
	gone := r.apply(1200, dv_append('alias:latest', '[alias-delete]'))
	assert dv_is_entry(gone, 2), gone
	// absent, as the single-node store answers it
	assert r.alias('latest') == '()', r.alias('latest')
	// an alias entry of any other form refuses and appends nothing
	bad := r.apply(1300, dv_append('alias:latest', '[alias-set]'))
	assert bad.contains('CXER5061'), bad
	assert r.head('alias:latest') == 2
}

fn test_the_view_is_rebuilt_from_the_journal_in_stamp_order() {
	mut r := dv_rig()
	docs := ['[order id=10]', '[order id=11]', '[order id=12]', '[order id=13]']
	addrs := docs.map(dv_addr(it))
	assert dv_is_entry(r.put(1000, docs[0]), 1)
	assert dv_is_entry(r.put(1100, docs[1]), 1)
	assert dv_is_entry(r.put(1200, docs[2]), 1)
	assert dv_is_entry(r.del(1300, docs[0]), 2)
	assert dv_is_entry(r.put(1400, docs[3]), 1)
	assert dv_is_entry(r.put(1500, docs[0]), 3)
	assert dv_is_entry(r.apply(1600, dv_append('alias:a', '[alias-set target=${addrs[1]}]')), 1)
	assert dv_is_entry(r.apply(1700, dv_append('alias:b', '[alias-set target=${addrs[2]}]')), 1)
	assert dv_is_entry(r.apply(1800, dv_append('alias:b', '[alias-delete]')), 2)
	before := r.docs()
	assert before == [addrs[1], addrs[2], addrs[3], addrs[0]]
	mut gs := r.gs
	gs.drop_doc_view('g')
	after := r.docs()
	assert after == before
	for i, a in addrs {
		assert r.get(a) == render_canonical(dv_doc(docs[i]))
	}
	assert r.stamp(addrs[0]) == 1500
	assert r.stamp(addrs[1]) == 1100
	assert r.stamp(addrs[2]) == 1200
	assert r.stamp(addrs[3]) == 1400
	assert r.alias('a') == render_canonical(store_str(addrs[1]))
	assert r.alias('b') == '()', r.alias('b')
}

fn test_two_voters_applying_the_same_log_answer_the_same_and_hold_the_same_view() {
	mut v1 := dv_rig()
	mut v2 := dv_rig()
	d := '[order id=20]'
	e := '[order id=21]'
	mut ans1 := []string{}
	mut ans2 := []string{}
	ans1 << v1.put(1000, d)
	ans2 << v2.put(1000, d)
	ans1 << v1.put(1100, e)
	ans2 << v2.put(1100, e)
	ans1 << v1.put(1200, d)
	ans2 << v2.put(1200, d)
	ans1 << v1.del(1300, e)
	ans2 << v2.del(1300, e)
	assert ans1 == ans2
	assert v1.docs() == v2.docs()
	assert v1.docs() == [dv_addr(d)]
}

fn (mut r DvRig) live_at(wall i64) []string {
	mut gs := r.gs
	return gs.doc_live_at('g', GrpHlc{ wall: wall }) or { panic(err) }
}

// §5.5: each put and delete carries its stamp, so the group answers the
// documents it held at any T — for each stream, its newest entry stamped at
// or below T — in (stamp, address) order
fn test_the_group_answers_the_documents_it_held_at_a_timestamp() {
	mut r := dv_rig()
	ds := ['[order id=30]', '[order id=31]', '[order id=32]']
	a := dv_addr(ds[0])
	b := dv_addr(ds[1])
	c := dv_addr(ds[2])
	assert dv_is_entry(r.put(10, ds[0]), 1)
	assert dv_is_entry(r.put(20, ds[1]), 1)
	assert dv_is_entry(r.del(30, ds[0]), 2)
	assert dv_is_entry(r.put(40, ds[2]), 1)
	assert dv_is_entry(r.put(50, ds[0]), 3)
	assert dv_is_entry(r.del(60, ds[1]), 2)
	assert r.live_at(5) == []
	assert r.live_at(10) == [a]
	assert r.live_at(15) == [a]
	assert r.live_at(25) == [a, b]
	assert r.live_at(30) == [b]
	assert r.live_at(45) == [b, c]
	assert r.live_at(55) == [b, c, a]
	assert r.live_at(65) == [c, a]
	assert r.live_at(1000) == [c, a]
	// the same after the view is rebuilt from the journal
	mut gs := r.gs
	gs.drop_doc_view('g')
	for t, want in {
		i64(5): []string{}
		10:      [a]
		25:      [a, b]
		30:      [b]
		45:      [b, c]
		55:      [b, c, a]
		65:      [c, a]
	} {
		assert r.live_at(t) == want, 'at ${t}'
	}
}

fn (mut r DvRig) query_at(wall i64, path string) []string {
	mut gs := r.gs
	rows, e, ok := gs.doc_query_at('g', path, GrpHlc{ wall: wall })
	assert ok, render_canonical(e)
	return rows.map('${it.stamp.wall} ${it.addr} ${render_canonical(it.row)}')
}

// §5.5 The query: each group answers its rows at T — the documents whose put
// is stamped at or below T and not deleted at or below T, read through its
// own document view — each row carrying its document's stamp, in (stamp,
// content address) order, document order within one document; a document
// deleted after T (so no longer in the view) still answers at T
fn test_a_group_answers_a_query_at_a_timestamp_with_each_rows_stamp() {
	mut r := dv_rig()
	ds := ['[order id=1 [line sku=a] [line sku=b]]', '[order id=2 [line sku=c]]',
		'[order id=3 [note x]]', '[order id=4 [line sku=d]]', '[order id=5 [line sku=e]]']
	a := ds.map(dv_addr(it))
	assert dv_is_entry(r.put(10, ds[0]), 1)
	assert dv_is_entry(r.put(20, ds[1]), 1)
	assert dv_is_entry(r.put(30, ds[2]), 1)
	assert dv_is_entry(r.del(40, ds[0]), 2)
	assert dv_is_entry(r.put(50, ds[3]), 1)
	assert dv_is_entry(r.put(60, ds[0]), 3)
	assert dv_is_entry(r.put(70, ds[4]), 1)
	assert dv_is_entry(r.del(80, ds[4]), 2)
	la := '[line sku=a]'
	lb := '[line sku=b]'
	lc := '[line sku=c]'
	ld := '[line sku=d]'
	le := '[line sku=e]'
	for round in 0 .. 2 {
		assert r.query_at(5, '//line') == [], 'round ${round}'
		assert r.query_at(25, '//line') == ['10 ${a[0]} ${la}', '10 ${a[0]} ${lb}',
			'20 ${a[1]} ${lc}'], 'round ${round}'
		assert r.query_at(45, '//line') == ['20 ${a[1]} ${lc}'], 'round ${round}'
		assert r.query_at(55, '//line') == ['20 ${a[1]} ${lc}', '50 ${a[3]} ${ld}'], 'round ${round}'
		assert r.query_at(65, '//line') == ['20 ${a[1]} ${lc}', '50 ${a[3]} ${ld}',
			'60 ${a[0]} ${la}', '60 ${a[0]} ${lb}'], 'round ${round}'
		// deleted at 80: not in the view, held at 75
		assert r.query_at(75, '//line') == ['20 ${a[1]} ${lc}', '50 ${a[3]} ${ld}',
			'60 ${a[0]} ${la}', '60 ${a[0]} ${lb}', '70 ${a[4]} ${le}'], 'round ${round}'
		assert r.query_at(85, '//line') == ['20 ${a[1]} ${lc}', '50 ${a[3]} ${ld}',
			'60 ${a[0]} ${la}', '60 ${a[0]} ${lb}'], 'round ${round}'
		assert r.query_at(85, '//note') == ['30 ${a[2]} [note x]'], 'round ${round}'
		assert r.query_at(65, '//line[= \$_@sku "c"]') == ['20 ${a[1]} ${lc}'], 'round ${round}'
		// a path the store does not answer refuses as the store does
		mut gs := r.gs
		_, e, ok := gs.doc_query_at('g', '//line[', GrpHlc{ wall: 85 })
		assert !ok && render_canonical(e).contains('CXER5012'), render_canonical(e)
		// the second round reads a view rebuilt from the journal
		gs.drop_doc_view('g')
	}
}

// a one-voter group whose host runs, applying through the GroupServe: a put
// is proposed and stamped by the leaseholder as on a daemon
fn dv_live() &GroupServe {
	mut gs := &GroupServe{}
	local := store_open_impl('mem://', '', '', false, true, map[string]string{})
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	mut gsr := gs
	apply := fn [mut gsr] (group string, e GrpEntry) string {
		return gsr.apply(group, e)
	}
	mut h := group_host_open_on(1, &DvDisk{}, GrpCfg{}, DvNull{}, apply, 1) or { panic(err) }
	h.add_group('g', [u32(1)], 0)
	gs.host = h
	h.quiet = true
	h.start()
	for _ in 0 .. 300 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	return gs
}

fn dv_live_put(mut gs GroupServe, doc string) string {
	return gs.host.propose_stamped('g', dv_append('doc:' + dv_addr(doc), '[doc-put ${doc}]').bytes(),
		5 * time.second, GrpHlc{}) or { panic('propose: ${err}') }
}

fn dv_rows(mut gs GroupServe, path string, t GrpHlc) []string {
	rows, e, ok := gs.doc_query('g', path, t, 5 * time.second)
	assert ok, render_canonical(e)
	return rows.map('${it.addr} ${render_canonical(it.row)}')
}

// §5.5 The query, at the leaseholder: the read at T moves the group's HLC
// past T, so a put made after the read is stamped above T, and waits until
// every entry in the leaseholder's log is applied — the answer at T is a
// snapshot: a second read at T answers the same rows, whatever was put in
// between, and a read at a later T sees the later puts
fn test_a_read_at_t_at_the_leaseholder_is_a_snapshot() {
	mut gs := dv_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	ds := ['[order id=1 [line sku=a]]', '[order id=2 [line sku=b]]', '[order id=3 [line sku=c]]',
		'[order id=4 [line sku=d]]']
	a := ds.map(dv_addr(it))
	assert dv_live_put(mut gs, ds[0]).starts_with('[entry ')
	assert dv_live_put(mut gs, ds[1]).starts_with('[entry ')
	t1 := gs.host.hlc_now()
	assert dv_live_put(mut gs, ds[2]).starts_with('[entry ')
	want1 := ['${a[0]} [line sku=a]', '${a[1]} [line sku=b]']
	assert dv_rows(mut gs, '//line', t1) == want1
	// a T ahead of the leaseholder's clock: a put made after the read is
	// stamped above it, so the read at T answers the same rows again
	ahead := GrpHlc{
		wall: gs.host.hlc_now().wall + i64(time.second)
	}
	want2 := ['${a[0]} [line sku=a]', '${a[1]} [line sku=b]', '${a[2]} [line sku=c]']
	assert dv_rows(mut gs, '//line', ahead) == want2
	assert dv_live_put(mut gs, ds[3]).starts_with('[entry ')
	st := gs.doc_stamp('g', a[3]) or { panic('no stamp') }
	assert ahead.less(st), 'a put after the read at ${ahead} is stamped ${st}'
	assert dv_rows(mut gs, '//line', ahead) == want2
	assert dv_rows(mut gs, '//line', gs.host.hlc_now()) == [want2[0], want2[1], want2[2],
		'${a[3]} [line sku=d]']
	assert dv_rows(mut gs, '//line', t1) == want1
}

fn dv_row(addr string, wall i64, logical u32, text string) GrpRow {
	return GrpRow{
		addr:  addr
		stamp: GrpHlc{
			wall:    wall
			logical: logical
		}
		row:   dv_doc(text)
	}
}

fn dv_gathered(rows []GrpRow) []string {
	return rows.map('${it.stamp.wall}.${it.stamp.logical} ${it.addr} ${render_canonical(it.row)}')
}

// §5.5 The query, the gather: the handle merges the groups' rows by (stamp,
// content address), document order within one document (a document lives in
// one group, so its rows arrive together and in order); a limit keeps the
// first rows of the merge; a group that refused fails the whole query with
// its refusal, naming the group — never a partial answer
fn test_the_gather_merges_the_groups_rows_by_stamp_then_address() {
	g1 := GrpAnswer{
		group: 'g1'
		ok:    true
		rows:  [dv_row('sha2-256:bb', 10, 0, '[x n=1]'), dv_row('sha2-256:bb', 10, 0, '[x n=2]'),
			dv_row('sha2-256:aa', 40, 1, '[x n=7]')]
	}
	g2 := GrpAnswer{
		group: 'g2'
		ok:    true
		rows:  [dv_row('sha2-256:cc', 5, 0, '[x n=0]'), dv_row('sha2-256:aa', 10, 0, '[x n=3]'),
			dv_row('sha2-256:dd', 40, 0, '[x n=6]')]
	}
	g3 := GrpAnswer{
		group: 'g3'
		ok:    true
		rows:  [dv_row('sha2-256:ee', 20, 0, '[x n=4]'), dv_row('sha2-256:ee', 20, 0, '[x n=5]')]
	}
	want := ['5.0 sha2-256:cc [x n=0]', '10.0 sha2-256:aa [x n=3]', '10.0 sha2-256:bb [x n=1]',
		'10.0 sha2-256:bb [x n=2]', '20.0 sha2-256:ee [x n=4]', '20.0 sha2-256:ee [x n=5]',
		'40.0 sha2-256:dd [x n=6]', '40.1 sha2-256:aa [x n=7]']
	for order in [[g1, g2, g3], [g3, g2, g1], [g2, g3, g1]] {
		rows, e, ok := grp_gather(order, 0)
		assert ok, render_canonical(e)
		assert dv_gathered(rows) == want
		lim, _, lok := grp_gather(order, 3)
		assert lok && dv_gathered(lim) == want[..3]
	}
	empty, _, nok := grp_gather([]GrpAnswer{}, 0)
	assert nok && empty.len == 0
	bad := GrpAnswer{
		group: 'g2'
		ok:    false
		err:   mk_err('cx-err:CXER5064', 'E_XSP_STORE_TXN: reason=too-old the read at 5.0 is older than the oldest stamp held')
	}
	for order in [[g1, bad, g3], [bad, g1, g3], [g1, g3, bad]] {
		_, e, ok := grp_gather(order, 0)
		msg := render_canonical(e)
		assert !ok && msg.contains('CXER5064') && msg.contains('reason=too-old')
			&& msg.contains('group g2'), msg
	}
}

fn dv_req(text string) cx.Element {
	return *(cx.parse(text) or { panic(err) }).elements[0].element()
}

// §5.5 The query, on the store wire: a group's [doc-query group= tenant=
// at= path= limit=?] answers one [doc-row stamp= [result doc= …]] item per
// row (an attribute's or a text node's value rides typed, as a query's
// row does), which the handle decodes back to the group's rows — the same
// addresses, stamps and values; a request without at= or path=, of another
// tenant, or on a path the store refuses, is refused
fn test_a_doc_query_request_answers_the_groups_rows_at_t_as_wire_items() {
	mut gs := dv_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	ds := ['[order id=1 [line sku=a] [line sku=b]]', '[order id=2 [line sku=c]]']
	for d in ds {
		assert dv_live_put(mut gs, d).starts_with('[entry ')
	}
	t := gs.host.hlc_now()
	assert dv_live_put(mut gs, '[order id=3 [line sku=z]]').starts_with('[entry ')
	for path in ['//line', '//line/@sku', '//order[= \$_@id 2]'] {
		want, _, wok := gs.doc_query_at('g', path, t)
		assert wok
		items, e, ok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="${path}"]'))
		assert ok, render_canonical(e)
		assert items.len == want.len, path
		got := grp_doc_rows_of(items) or { panic(err) }
		assert got.map('${it.addr} ${it.stamp.str()} ${render_canonical(it.row)}') == want.map('${it.addr} ${it.stamp.str()} ${render_canonical(it.row)}'), path
	}
	sitems, _, sok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="//line/@sku"]'))
	assert sok
	scalars := grp_doc_rows_of(sitems) or { panic(err) }
	assert scalars.map(render_canonical(it.row)) == ['a', 'b', 'c']
	lim, _, lok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="//line" limit=2]'))
	assert lok && lim.len == 2
	for bad, code in {
		'[doc-query group=g tenant=t path="//line"]':                      'CXER5016'
		'[doc-query group=g tenant=t at="${t.str()}"]':                    'CXER5016'
		'[doc-query group=g tenant=t at="x" path="//line"]':               'CXER5016'
		'[doc-query group=g tenant=u at="${t.str()}" path="//line"]':      'CXER5061'
		'[doc-query group=h tenant=t at="${t.str()}" path="//line"]':      'CXER5061'
		'[doc-query group=g tenant=t at="${t.str()}" path="//line["]':     'CXER5012'
	} {
		_, e, ok := gs.doc_query_items(dv_req(bad))
		assert !ok && render_canonical(e).contains(code), '${bad}: ${render_canonical(e)}'
	}
}

// §5.5 explain-query names the groups: a [doc-query … explain=true] answers
// the group's own plan for the path on its document view — the §6.5–§6.8
// seek, or the scan — and the rows it answers at T, as one [group name=
// rows= …] item; the handle reads it back as that group's plan
fn test_a_doc_query_with_explain_answers_the_groups_plan_and_its_rows() {
	mut gs := dv_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	for d in ['[order id=1 [line sku=a] [line sku=b]]', '[order id=2 [line sku=c]]'] {
		assert dv_live_put(mut gs, d).starts_with('[entry ')
	}
	t := gs.host.hlc_now()
	items, e, ok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="//line" explain=true]'))
	assert ok, render_canonical(e)
	assert items == ['[group name=g rows=3 [scan]]'], items.str()
	plan := grp_doc_plan_of(items) or { panic(err) }
	assert render_canonical(plan) == '[group name=g rows=3 [scan]]'
	none_items, _, nok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="//none" explain=true]'))
	assert nok && none_items == ['[group name=g rows=0 [scan]]'], none_items.str()
	_, be, bok := gs.doc_query_items(dv_req('[doc-query group=g tenant=t at="${t.str()}" path="//line[" explain=true]'))
	assert !bok && render_canonical(be).contains('CXER5012')
}

// distributed_store.md §5.5 Insertion order: a handle sends the newest stamp
// it has seen with each put (`seen=`), and the leaseholder raises its HLC past
// it before it stamps — a put carrying a stamp an hour ahead of the group's
// clock is stamped above it; one without is stamped at the group's clock
fn test_a_put_carrying_the_handles_newest_stamp_is_stamped_above_it() {
	mut gs := dv_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	st := gs.host.status('g') or { panic(err) }
	ahead := GrpHlc{
		wall:    gs.host.hlc_now().wall + 3_600_000_000_000
		logical: 7
	}
	da := '[order id=1 [line sku=a]]'
	req := dv_req(dv_append('doc:' + dv_addr(da), '[doc-put ${da}]').replace('[journal-append group=g tenant=t ',
		'[journal-append group=g tenant=t seen="${ahead.str()}" '))
	floor := grp_append_floor(mut gs, 'g', 'doc:' + dv_addr(da), st.term, req)
	gs.host.propose_stamped('g', render_canonical(cx.mk_element(req)).bytes(), 5 * time.second,
		floor) or { panic(err) }
	sa := gs.doc_stamp('g', dv_addr(da)) or { panic('no stamp') }
	assert ahead.less(sa), 'stamped ${sa.str()} at or under seen=${ahead.str()}'
	// the next put without seen= is stamped above it too (the group's HLC rose)
	db := '[order id=2 [line sku=b]]'
	assert dv_live_put(mut gs, db).starts_with('[entry ')
	sb := gs.doc_stamp('g', dv_addr(db)) or { panic('no stamp') }
	assert sa.less(sb)
	// a request without seen= keeps the stream's floor
	plain := dv_req(dv_append('doc:x', '[doc-put [order id=3]]'))
	assert grp_append_floor(mut gs, 'g', 'doc:x', st.term, plain).less(ahead)
}

// a [query [term "<term>"]] as a program builds it (the term a string value)
fn dv_ftq(name string, term string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'query'
		items: [
			cx.mk_element(cx.Element{
				name:  name
				items: [cx.mk_string(term)]
			}),
		]
	})
}

fn dv_ft_req(t GrpHlc, q cx.Node, more string) cx.Element {
	return dv_req('[doc-query group=g tenant=t at="${t.str()}" path="" ${more} [ft-query::bytes 0x${sxj_image(q)}]]')
}

// distributed_store.md §5.5 Ranked text, a group's side: a doc-query carrying
// [ft-query …] answers the group's statistics for the query at T (no
// [ft-stats …]: its live documents, their summed length, each term's
// document frequency — an Index's over the documents held at T), its hits
// scored with the statistics sent (each [ft-hit stamp= addr= own= [result …]]:
// the result a search with those statistics answers, the document's key and
// whether it has its own id), and, with [ft-rank …], how many of its
// documents held at T come before each key; a put after T is in none of them
fn test_a_doc_query_with_an_ft_query_answers_the_groups_statistics_hits_and_ranks() {
	mut gs := dv_live()
	defer {
		mut h := gs.host
		h.stop()
	}
	ds := ['[order id=1 [note "fast fast database"]]', '[order [note "a slow database server"]]',
		'[order id=3 [note "nothing here"]]']
	for d in ds {
		assert dv_live_put(mut gs, d).starts_with('[entry ')
	}
	t := gs.host.hlc_now()
	assert dv_live_put(mut gs, '[order id=4 [note "database after T"]]').starts_with('[entry ')
	qn := dv_ftq('term', 'database')
	docs := ds.map(dv_doc(it))
	idx := code.ft_build_index(docs, code.FtBuildOpts{})
	want := code.ft_index_stats(idx, qn) or { panic('stats') }
	items, e, ok := gs.doc_ft_items('g', t, dv_ft_req(t, qn, ''))
	assert ok, render_canonical(e)
	assert items == [grp_ft_stats_text(want)], items.str()
	assert want.live == 3 && want.df['databas'] + want.df['database'] == 2, items.str()
	// the hits, scored with statistics as if the store held 10 more documents
	mut st := want
	st.live += 10
	st.total_len += 40
	stn := (cx.parse(grp_ft_stats_text(st)) or { panic(err) }).elements[0]
	hits, he, hok := gs.doc_ft_items('g', t, dv_ft_req(t, qn, 'limit=5 [ft-stats::bytes 0x${sxj_image(stn)}]'))
	assert hok, render_canonical(he)
	fx := code.ft_index_of(idx) or { panic('index') }
	res := code.ft_search_impl(fx, qn, code.FtSearchOpts{
		limit: 5
		stats: &st
	})
	rs := res.element().items
	assert hits.len == 2 && rs.len == 2, hits.str()
	keys := gs.doc_live_at('g', t) or { panic(err) }
	for i, h in hits {
		hel := (cx.parse(h) or { panic(err) }).elements[0].element()
		assert hel.name == 'ft-hit'
		assert render_canonical(hel.items.filter(it.is_element())[0]) == render_canonical(rs[i])
		addr := hel.attr('addr')
		assert addr in keys
		assert hel.attr('own') == if addr == dv_addr(ds[0]) { 'true' } else { 'false' }
		st0 := gs.doc_stamp('g', addr) or { panic('no stamp') }
		assert hel.attr('stamp') == st0.str()
	}
	// the ranks: the documents before each key
	k1 := gs.doc_stamp('g', keys[1]) or { panic('no stamp') }
	kn := (cx.parse('[keys [k stamp="${k1.str()}" addr="${keys[1]}"] [k stamp="${t.str()}" addr="zz"] [k stamp="0.0" addr=""]]') or {
		panic(err)
	}).elements[0]
	ranks, re, rok := gs.doc_ft_items('g', t, dv_ft_req(t, qn, '[ft-rank::bytes 0x${sxj_image(kn)}]'))
	assert rok, render_canonical(re)
	assert ranks == ['[ft-rank n=1]', '[ft-rank n=3]', '[ft-rank n=0]'], ranks.str()
	// a query the search refuses answers its refusal
	_, be, bok := gs.doc_ft_items('g', t, dv_ft_req(t, dv_ftq('nope', 'x'), ''))
	assert !bok && render_canonical(be).contains('CXER1205'), render_canonical(be)
}
