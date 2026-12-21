module store

// cx-private#2073 (bar point 3), defect 3: a voter that catches up from an
// image takes the leaseholder's entries, stream heads and request-id window
// (group-image-now), but not the timestamp index the same slots hold
// (distributed_store.md §5.3: each stream's newest stamp, the stamps of the
// newest entries, the highest stamp the index dropped). A read at timestamp T
// on that voter (GroupServe answers it from grp_seq_at once it holds the
// lease) found no stamp for the stream and answered the whole stream: entries
// appended after T included. A voter that caught up from an image answers a
// read at T as the leaseholder does.
import code { caps_set_all, render_canonical }
import cx
import os
import sync
import encoding.hex

const gis_window = 16

fn gis_req(rid string, i int) []u8 {
	ev := cx.mk_element(cx.Element{
		name:  'n'
		items: [cx.mk_int(i64(i))]
	})
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:gis-writer')),
		cx.mk_entry('authority', cx.mk_string('operator')),
		cx.mk_entry('stream', cx.mk_string('agg')),
	])
	return '[journal-append group="g" tenant="t" rid="${rid}" [event::bytes 0x${sxj_image(ev)}] [attribution::bytes 0x${sxj_image(attribution)}]]'.bytes()
}

fn gis_stamp(i int) GrpHlc {
	return GrpHlc{
		wall: i64(1_790_000_000_000_000_000) + i64(i) * 1000
	}
}

fn gis_entry(index int, i int) GrpEntry {
	return GrpEntry{
		index: u64(index)
		data:  grp_stamp_data(gis_stamp(i), gis_req('r${i}', i))
	}
}

fn gis_serve(root string) &GroupServe {
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{
		rid_window: gis_window
	}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return gs
}

fn gis_handle(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal') }
	return gj.attach() or { panic('attach') }
}

// gis_seq_at — the last seq of stream `agg` a read at `t` sees on `gs`, or
// the refusal (too-old …)
fn gis_seq_at(mut gs GroupServe, t GrpHlc) string {
	h := gis_handle(mut gs)
	head := grp_pitr_seq(h, 'agg')
	j, _, _ := jrn_get_open(h)
	ms := store_lookup(j.store_id) or { panic('store') }
	sh := 'agg'.bytes().hex()
	seq := grp_seq_at(ms, 'g', sh, head, t, grp_dropped_high(ms, 'g')) or { return err.msg() }
	return '${seq}'
}

// gis_catch_up — voter `b` catches up from leaseholder `a` as an install does
// from grp_image_rids_version on (GroupServe.take_image_locked): the
// leaseholder's state as it stands, through the wire's text, each stream to
// its head, then the answer recorded in one store batch
fn gis_catch_up(mut a GroupServe, mut b GroupServe) u64 {
	ah := gis_handle(mut a)
	bh := gis_handle(mut b)
	now0 := a.image_now('g') or { panic(err) }
	wire := cx.parse(render_canonical(cx.mk_element(now0))) or { panic(err) }
	now := wire.elements[0].element()
	for it in now.items {
		if it.is_element() && it.element().name == 'head' {
			el := it.element()
			stream := el.attr('stream')
			grp_take_stream(bh, ah, stream, grp_pitr_seq(bh, stream), el.attr('seq').i64(),
				el.attr('hash')) or { panic(err) }
		}
	}
	applied := now.attr('index').u64()
	grp_image_now_record(bh, 'g', b.rid_w(), applied, *now) or { panic(err) }
	return applied
}

fn test_a_read_at_a_timestamp_answers_the_same_on_a_voter_that_caught_up_from_an_image() {
	caps_set_all()
	ra := os.join_path(os.temp_dir(), 'cx_gis_a_${os.getpid()}')
	rb := os.join_path(os.temp_dir(), 'cx_gis_b_${os.getpid()}')
	for r in [ra, rb] {
		os.rmdir_all(r) or {}
	}
	defer {
		for r in [ra, rb] {
			os.rmdir_all(r) or {}
		}
	}
	mut a := gis_serve(ra)
	mut b := gis_serve(rb)
	// the leaseholder applies 30 stamped appends (seq i+1 at stamp i); its
	// index holds the newest 16, and has dropped the stamps of the first 14
	for i in 0 .. 30 {
		a.apply('g', gis_entry(i + 1, i))
	}
	at := gis_catch_up(mut a, mut b)
	assert at == 30
	// reads at a stamp inside the window, at the newest, past it, and below
	// what the index dropped
	for t in [gis_stamp(20), gis_stamp(25), gis_stamp(29), gis_stamp(40), gis_stamp(5)] {
		wa := gis_seq_at(mut a, t)
		wb := gis_seq_at(mut b, t)
		assert wa == wb, 'a read at ${t.str()}: the leaseholder answers ${wa}, the voter that caught up from the image ${wb}'
	}
	assert gis_seq_at(mut a, gis_stamp(20)) == '21', 'the leaseholder sees seq 21 at stamp 20'
	// the next stamped append moves the index the same way on both
	a.apply('g', gis_entry(31, 30))
	b.apply('g', gis_entry(31, 30))
	for t in [gis_stamp(16), gis_stamp(17), gis_stamp(30)] {
		assert gis_seq_at(mut a, t) == gis_seq_at(mut b, t), 'after the next append, a read at ${t.str()}'
	}
}

// gis_between — the text of `s` between `a` and the next `b`
fn gis_between(s string, a string, b string) string {
	return s.all_after(a).all_before(b)
}

// An answer larger than one page (grp_image_now_page) comes in parts, each a
// piece of the one text the leaseholder rendered, so a full request-id window
// plus the timestamp index never outgrows the 16 MiB frame (the window alone
// was 8.78 MB at 121,508 ids on box-1's 200,000 row).
fn test_an_image_now_answer_past_one_page_comes_in_parts_that_rebuild_it() {
	caps_set_all()
	ra := os.join_path(os.temp_dir(), 'cx_gis_p_${os.getpid()}')
	os.rmdir_all(ra) or {}
	defer {
		os.rmdir_all(ra) or {}
	}
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${ra}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	mut gj := gs.journals['g'] or { panic('no') }
	h := gj.attach() or { panic('attach') }
	j, _, _ := jrn_get_open(h)
	mut ms := store_lookup(j.store_id) or { panic('store') }
	w := gs.rid_w()
	mut recs := []string{}
	for i in 0 .. 90000 {
		recs << '${u64(i) % w} 0123456789abcdef0123456789abcdef-${i} ${i + 1} 6167672e73747265616d'
	}
	store_flush_hold(mut ms)
	grp_rid_window_set(mut ms, 'g', w, recs.join(';') + ';')
	store_flush_release(mut ms) or { panic(err) }
	whole := render_canonical(cx.mk_element(gs.image_now('g') or { panic(err) }))
	assert whole.len > grp_image_now_page, 'the answer fits one page (${whole.len} bytes): the test needs more ids'
	mut srv := &StoreXspServer{
		mu:     sync.new_mutex()
		groups: gs
	}
	srv.next_conn++
	srv.conns[srv.next_conn] = &SxConn{
		id:          srv.next_conn
		out:         chan &SxOutFrame{cap: 16}
		open:        true
		established: true
	}
	mut c := srv.conns[srv.next_conn] or { panic('conn') }
	grp_image_now_reply(mut srv, mut gs, 'g', c.id, 1)
	mut b := []u8{}
	assert sx_out_try_pop(c, mut b), 'no answer'
	first := b.bytestr()
	assert first.contains('group-image-paged'), 'a paged answer, not ${first.len} bytes in one frame'
	token := gis_between(first, 'token="', '"')
	parts := gis_between(first, 'parts="', '"').int()
	size := gis_between(first, 'size="', '"').int()
	assert parts == (whole.len + grp_image_now_page - 1) / grp_image_now_page && size == whole.len
	mut text := []u8{}
	for i in 0 .. parts {
		req := (cx.parse('[group-image-part group="g" tenant="t" token="${token}" part="${i}"]') or {
			panic(err)
		}).elements[0].element()
		sx_group_image_part_locked(mut srv, mut c, 2 + i, req)
		mut pb := []u8{}
		assert sx_out_try_pop(c, mut pb), 'no part ${i}'
		assert pb.len < 16777216, 'part ${i} is ${pb.len} bytes: past the frame'
		text << hex.decode(gis_between(pb.bytestr(), 'piece "', '"')) or { panic(err) }
	}
	assert text.bytestr() == whole, 'the parts rebuild the answer'
	// every part was sent: the text is dropped, and a part asked again refuses
	req := (cx.parse('[group-image-part group="g" tenant="t" token="${token}" part="0"]') or {
		panic(err)
	}).elements[0].element()
	sx_group_image_part_locked(mut srv, mut c, 99, req)
	mut eb := []u8{}
	assert sx_out_try_pop(c, mut eb)
	assert eb.bytestr().contains('no image-now answer'), eb.bytestr()
}
