module store

// cx-private#2073 (bar point 3): a voter that caught up from an image held
// the image's entries (the take re-lands them byte-identical) but not the
// request ids they were appended with. A client that lost an answer retries
// its request; the leaseholder and every voter that applied the first entry
// answer its receipt and append nothing (distributed_store.md §Writing:
// "Every voter decides this the same way"), and the voter that caught up
// from the image appended it again. On box-1's proc-ownership-move row (40,000
// pre-copied, 64 writers, keep-bytes=0, one g1 voter stopped 90 s) that
// voter's journal forked by a block of 64 retries after a leaseholder change,
// every later image to it was refused (prev-hash, CXER5061), and the group
// refused the pre-copy's appends once a second voter lagged. A voter that
// catches up from an image holds the request-id window a voter that applied
// those entries holds, so a retry answers the same on every voter.
import code { caps_set_all, render_canonical }
import cx
import os

const gir_window = 16

fn gir_req(rid string, i int) []u8 {
	ev := cx.mk_element(cx.Element{
		name:  'n'
		items: [cx.mk_int(i64(i))]
	})
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:gir-writer')),
		cx.mk_entry('authority', cx.mk_string('operator')),
		cx.mk_entry('stream', cx.mk_string('agg')),
	])
	return '[journal-append group="g" tenant="t" rid="${rid}" [event::bytes 0x${sxj_image(ev)}] [attribution::bytes 0x${sxj_image(attribution)}]]'.bytes()
}

fn gir_seq(answer string) string {
	d := cx.parse(answer) or { panic('answer: ${answer}') }
	assert d.elements.len > 0 && d.elements[0].is_element(), answer
	e := d.elements[0].element()
	assert e.name == 'entry', 'an entry, not ${answer}'
	return jrn_entry_attr(e, 'seq')
}

fn gir_serve(root string) &GroupServe {
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{
		rid_window: gir_window
	}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return gs
}

fn gir_handle(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal') }
	return gj.attach() or { panic('attach') }
}

fn gir_head(mut gs GroupServe) (string, string) {
	h := gir_handle(mut gs)
	e := jrn_head([h, store_str('agg')]) or { panic('no head') }
	assert e.is_element()
	return jrn_entry_attr(e.element(), 'seq'), jrn_entry_attr(e.element(), 'hash')
}

// gir_catch_up — voter `b` catches up from leaseholder `a`'s image, as a
// voter's install does from the group version grp_image_rids_version on
// (GroupServe.take_image_locked): the leaseholder's state as it stands
// (`group-image-now`: GroupServe.image_now), each stream taken to its head,
// then the request-id window and the applied index in one store batch
fn gir_catch_up(mut a GroupServe, mut b GroupServe) u64 {
	ah := gir_handle(mut a)
	bh := gir_handle(mut b)
	// the answer crosses the wire as text (sx_reply_locked: render_canonical)
	now0 := a.image_now('g') or { panic(err) }
	wire := cx.parse(render_canonical(cx.mk_element(now0))) or { panic(err) }
	now := wire.elements[0].element()
	assert now.attr('w').u64() == b.rid_w()
	for it in now.items {
		if !it.is_element() {
			continue
		}
		el := it.element()
		if el.name == 'head' {
			stream := el.attr('stream')
			grp_take_stream(bh, ah, stream, grp_pitr_seq(bh, stream), el.attr('seq').i64(),
				el.attr('hash')) or { panic(err) }
		}
	}
	applied := now.attr('index').u64()
	grp_image_now_record(bh, 'g', b.rid_w(), applied, *now) or { panic(err) }
	return applied
}

fn test_a_retry_answers_the_same_on_a_voter_that_caught_up_from_an_image() {
	caps_set_all()
	ra := os.join_path(os.temp_dir(), 'cx_gir_a_${os.getpid()}')
	rb := os.join_path(os.temp_dir(), 'cx_gir_b_${os.getpid()}')
	for r in [ra, rb] {
		os.rmdir_all(r) or {}
	}
	defer {
		for r in [ra, rb] {
			os.rmdir_all(r) or {}
		}
	}
	mut a := gir_serve(ra)
	mut b := gir_serve(rb)
	// the leaseholder applies 30 appends; the window holds the last 16 ids
	mut first := map[string]string{}
	for i in 0 .. 30 {
		ans := a.apply('g', GrpEntry{ index: u64(i + 1), data: gir_req('r${i}', i) })
		first['r${i}'] = gir_seq(ans)
	}
	// voter b, which held none of them, catches up from the image at 30
	at := gir_catch_up(mut a, mut b)
	assert at == 30
	sa, ha := gir_head(mut a)
	sb, hb := gir_head(mut b)
	assert sa == sb && ha == hb, 'the image lands the chain'
	// a client that lost the answer of r25 retries it: entry 31 on every voter
	retry := GrpEntry{
		index: 31
		data:  gir_req('r25', 25)
	}
	ra31 := a.apply('g', retry)
	rb31 := b.apply('g', retry)
	assert gir_seq(ra31) == first['r25'], 'the leaseholder answers the first receipt: ${ra31}'
	assert gir_seq(rb31) == first['r25'], 'voter b, caught up from the image, appended the retry of r25 again (seq ${gir_seq(rb31)}, first receipt ${first['r25']}): its journal forks from the leaseholder\'s'
	// a new append lands at the same seq and hash on both
	a.apply('g', GrpEntry{ index: 32, data: gir_req('r30', 30) })
	b.apply('g', GrpEntry{ index: 32, data: gir_req('r30', 30) })
	sa2, ha2 := gir_head(mut a)
	sb2, hb2 := gir_head(mut b)
	assert sa2 == sb2 && ha2 == hb2, 'the chains agree after the retry: ${sa2} ${ha2} / ${sb2} ${hb2}'
	// an id older than the window appends again on both, the same way
	old := GrpEntry{
		index: 33
		data:  gir_req('r2', 2)
	}
	assert gir_seq(a.apply('g', old)) == gir_seq(b.apply('g', old))
}
