module store

// cx-private#2036 (box-1 kind5d, store 14981ea0, 11-24): on the kind upgrade
// scenario one voter (cxs-0, behind on group g) caught up from the
// leaseholder's image about once a minute (35 installs, ~131 k request ids
// and stamped slots each) and its refs stack went from 2 to 243 levels
// (11.3 GB; kind5 before it: 495 levels, 23 GB, the Docker disk full); the
// voters that installed nothing stayed at 17 levels / 589 MB. Each install
// (grp_image_now_record) rewrites the whole request-id window and timestamp
// index, so its checkpoint level is window-sized and almost every record of
// the level below it is dead. Past the cold cap the stack never rebased
// (cx-platform-store#16: `live <= cap` gated the quarter rule) and a level
// past the cap never merges, so the stack grew by one window a install for
// the life of the voter. After any number of installs the stack holds about
// its live refs, not one window more for each install.
import code { caps_set_all, render_canonical }
import cx
import os

const gim_window = 128

fn gim_req(rid string, i int) []u8 {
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

fn gim_handle(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal') }
	return gj.attach() or { panic('attach') }
}

fn gim_head(mut gs GroupServe) (string, string) {
	h := gim_handle(mut gs)
	e := jrn_head([h, store_str('agg')]) or { panic('no head') }
	assert e.is_element()
	return jrn_entry_attr(e.element(), 'seq'), jrn_entry_attr(e.element(), 'hash')
}

// gim_catch_up — voter `b` catches up from leaseholder `a`'s image, as a
// voter's install does from the group version grp_image_rids_version on
// (GroupServe.take_image_locked): the leaseholder's state as it stands
// (`group-image-now`: GroupServe.image_now), each stream taken to its head,
// then the request-id window and the applied index in one store batch
fn gim_catch_up(mut a GroupServe, mut b GroupServe) u64 {
	ah := gim_handle(mut a)
	bh := gim_handle(mut b)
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

fn gim_serve(root string) &GroupServe {
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{
		rid_window: gim_window
	}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return gs
}

fn gim_store(mut gs GroupServe) &MemStore {
	h := gim_handle(mut gs)
	j, _, ok := jrn_get_open(h)
	assert ok
	return store_lookup(j.store_id) or { panic('store') }
}

// gim_stack — the records of every level of the store's refs stack (live and
// dead: the merge policy's weight) and its live refs
fn gim_stack(ms &MemStore) (int, int) {
	live := store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	mut n := 0
	if ms.cold != unsafe { nil } {
		for l in ms.cold.levels {
			n += l.size()
		}
	}
	return n, live
}

fn test_a_voter_that_catches_up_from_images_keeps_its_refs_stack_near_its_live_refs() {
	caps_set_all()
	ra := os.join_path(os.temp_dir(), 'cx_gim_a_${os.getpid()}')
	rb := os.join_path(os.temp_dir(), 'cx_gim_b_${os.getpid()}')
	for r in [ra, rb] {
		os.rmdir_all(r) or {}
	}
	defer {
		for r in [ra, rb] {
			os.rmdir_all(r) or {}
		}
	}
	mut a := gim_serve(ra)
	mut b := gim_serve(rb)
	// voter b's caps at the scale of the test: a cap of 64 records (the
	// window alone is past it, as kind's ~131 k ids are past 2^18) and a
	// checkpoint at every install
	mut bs := gim_store(mut b)
	bs.cold_cap = 64
	bs.refs_floor = 16
	mut idx := 0
	for i in 0 .. gim_window {
		idx++
		a.apply('g', GrpEntry{ index: u64(idx), data: gim_req('w${i}', i) })
	}
	installs := 24
	mut sizes := []int{}
	mut lives := []int{}
	for k in 0 .. installs {
		// the leaseholder moves on a little; voter b, behind, installs its image
		for i in 0 .. 4 {
			idx++
			a.apply('g', GrpEntry{ index: u64(idx), data: gim_req('k${k}-${i}', 1000 + k * 4 + i) })
		}
		at := gim_catch_up(mut a, mut b)
		assert at == u64(idx)
		bs = gim_store(mut b)
		store_ckpt_join(mut bs)
		n, live := gim_stack(bs)
		sizes << n
		lives << live
	}
	sa, ha := gim_head(mut a)
	sb, hb := gim_head(mut b)
	assert sa == sb && ha == hb, 'the images land the chain'
	n := sizes[installs - 1]
	live := lives[installs - 1]
	assert live > 64, 'the live refs are past the cap (${live})'
	// a window's worth of rewritten ids may stand above the live refs
	// (the last install's level, before a checkpoint folds it) — never one
	// for each install
	assert n <= 2 * live + 4 * gim_window, 'after ${installs} image installs the refs stack holds ${n} records for ${live} live refs (per install: ${sizes})'
	// the stack grows by what an install changes (its live refs and the
	// records they shadow, folded by the rebase above) — never a window an
	// install (#2036: +530 records an install for a 128-id window)
	half := sizes[installs / 2 - 1]
	per := (n - half) / (installs - installs / 2)
	assert per < gim_window / 2, 'the refs stack grows a window with every install: ${half} records after ${installs / 2}, ${n} after ${installs} (per install: ${sizes}; live ${lives})'
}

// cx-private#2036 (box-1 kind5e, store faa4e09, 11-24): with the refs stack
// fixed, the upgrade's catching-up voter (cxs-0) died on a store OOM — `vgc:
// out of memory: 74100150 bytes requested; arenas 249/249 ... heap_live 1029
// MB` — four restarts. Its manifest took a ~74 MB text append at each install
// (sampler: .cxpack-manifest 166 B -> 74,006,809 B, then 73.8-74.3 MB again
// after every checkpoint). grp_image_now_record deleted and re-set every
// request id and timestamp-index entry of the window, unchanged or not, and
// past a checkpoint those aliases are cold, so each install's commit carried
// a removal and a set record for the whole window: one window-sized string
// (lines.join, the log record, the seal's payload) an install. An install
// records only what the leaseholder's image changes.
fn test_an_image_install_records_only_what_the_image_changed() {
	caps_set_all()
	ra := os.join_path(os.temp_dir(), 'cx_gid_a_${os.getpid()}')
	rb := os.join_path(os.temp_dir(), 'cx_gid_b_${os.getpid()}')
	for r in [ra, rb] {
		os.rmdir_all(r) or {}
	}
	defer {
		for r in [ra, rb] {
			os.rmdir_all(r) or {}
		}
	}
	mut a := gim_serve(ra)
	mut b := gim_serve(rb)
	mut bs := gim_store(mut b)
	bs.refs_floor = 1 << 30 // no checkpoint between the installs measured
	mut idx := 0
	for i in 0 .. gim_window {
		idx++
		a.apply('g', GrpEntry{ index: u64(idx), data: gim_req('w${i}', i) })
	}
	// the first install brings the whole window; a checkpoint makes it cold,
	// as the voter's checkpoints did in kind
	gim_catch_up(mut a, mut b)
	bs = gim_store(mut b)
	store_cxpack_checkpoint(mut bs) or { panic(err) }
	mut per := []int{}
	for k in 0 .. 8 {
		for i in 0 .. 4 {
			idx++
			a.apply('g', GrpEntry{ index: u64(idx), data: gim_req('d${k}-${i}', 2000 + k * 4 + i) })
		}
		bs = gim_store(mut b)
		d0 := bs.refs_delta
		at := gim_catch_up(mut a, mut b)
		assert at == u64(idx)
		bs = gim_store(mut b)
		per << bs.refs_delta - d0
	}
	sa, ha := gim_head(mut a)
	sb, hb := gim_head(mut b)
	assert sa == sb && ha == hb, 'the images land the chain'
	// four new requests a install: their entries, ids, slots and stamps — not
	// the window (${gim_window} ids) removed and set again
	for d in per {
		assert d >= 0 && d < gim_window, 'an install of 4 new requests recorded ${d} refs records (per install: ${per}; window ${gim_window})'
	}
}
