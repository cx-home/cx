module cxstore

import os

// cx-private#2037 P22X step 4 (the leader flush, CX_2037_LEANAPP=1): an append's flush
// with lineage acts (W2's every flush) framed its refs + acts record as a record of its
// own — refs.bytes() and lin.bytes() copied, each packed into a fresh buffer, the record
// built in a fourth and then copied onto the flush's append buffer — where a flush with
// refs alone packs in the backend's kept buffer straight onto the append buffer
// (put_refs_record). W2-shaped read (store_leanapp_read_2037_test, box-2 split1): the log
// append was 2,513 B an append of the flush's 5,806. With the switch on, the record is
// framed onto the append buffer through kept buffers: the acts cost the collector
// nothing past the refs-only flush, and the log reads back the same records.

fn plr_obj(i int, j int) []u8 {
	return '[o put=${i} part=${j} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()
}

fn plr_hex(i int) string {
	return '0'.repeat(58) + '${100000 + i}'
}

fn plr_refs(i int) string {
	h := plr_hex(i)
	return 'D\t${h}\t${h}\nN\t656e7472792f742f${i}\t${h}\nD\t${h}\t${h}\n'
}

fn plr_lin(i int) string {
	h := plr_hex(i)
	return 'P\t${i}\tentry/t/${i}\t${h}\t${h}\t1733390000000\n' +
		'P\t${i + 1}\tstream/t/agg-${i}\t${h}\t${h}\t1733390000001\n'
}

// plr_spent — the collector bytes k flushes allocate together, over k flushes of three objects
// each (with lineage acts when `with_lin`), after 64 warm flushes
fn plr_spent(dir string, with_lin bool, k int) (u64, []string, []string) {
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.active_text_refs = false
	b.defer_sync = true
	for i in 0 .. 64 {
		for j in 0 .. 3 {
			b.put_object(plr_obj(-1 - i, j)) or { panic(err) }
		}
		b.flush_with_refs_lin(plr_refs(1000000 + i), if with_lin { plr_lin(1000000 + i) } else { '' }) or {
			panic(err)
		}
	}
	mut refs := []string{cap: k}
	mut lins := []string{cap: k}
	for i in 0 .. k {
		refs << plr_refs(i)
		lins << if with_lin { plr_lin(i) } else { '' }
	}
	mut spent := u64(0)
	for i in 0 .. k {
		for j in 0 .. 3 {
			b.put_object(plr_obj(i, j)) or { panic(err) }
		}
		a0 := gc_total_allocated()
		b.flush_with_refs_lin(refs[i], lins[i]) or { panic(err) }
		spent += gc_total_allocated() - a0
	}
	b.release()
	return spent, refs, lins
}

// plr_list_growth — what a list of records allocates as it grows by k entries past its
// first 64: the backend keeps one entry a record in active_lin, and that list's doubling
// (64.5 B an entry at k = 2000) is not part of framing the record
fn plr_list_growth(k int) u64 {
	mut l := []string{}
	for _ in 0 .. 64 {
		l << 'r'
	}
	a0 := gc_total_allocated()
	for _ in 0 .. k {
		l << 'r'
	}
	grew := gc_total_allocated() - a0
	assert l.len == 64 + k
	return grew
}

fn test_a_flush_with_lineage_acts_frames_its_record_through_kept_buffers_2037() {
	rec_arena_set(1)
	defer {
		rec_arena_set(0)
	}
	dir := os.join_path(os.vtmp_dir(), 'cx_plr2037_${os.getpid()}')
	defer {
		os.rmdir_all(dir) or {}
	}
	k := 2000
	bare, _, _ := plr_spent(dir, false, k)
	per, refs, lins := plr_spent(dir, true, k)
	list := plr_list_growth(k)
	println('pack_flush_lin_2037 leanapp=${rec_arena_on()} ${k} flushes: refs-only=${bare} B, with acts=${per} B, the kept list alone=${list} B (refs ${refs[0].len} B, acts ${lins[0].len} B)')
	// the log reads back every refs and lineage record after the reopen
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.seed_index() or { panic(err) }
	assert r.active_refs.len == 64 + k, 'refs records ${r.active_refs.len}'
	assert r.active_lin.len == 64 + k, 'lineage records ${r.active_lin.len}'
	for i in [0, k / 2, k - 1] {
		assert r.active_refs[64 + i] == refs[i]
		assert r.active_lin[64 + i] == lins[i]
	}
	r.release()
	// totals, not averages: the difference of two truncated averages moves by a byte
	assert per <= bare + list + 8 * u64(k), '${k} flushes with lineage acts allocated ${per} B, without them ${bare} B, the kept list grew by ${list} B (bar: 8 B a flush past the list)'
}

// the record put_lin_record frames is pack_active_lin_record's, byte for byte: packed
// texts, texts packing would not shorten, texts with the escape byte, no refs
fn test_put_lin_record_frames_the_same_bytes_as_pack_active_lin_record_2037() {
	mut b := PackObjectBackend{}
	esc := [u8(0x41), digest_pack_escape, u8(0x42)].bytestr()
	cases := [[plr_refs(7), plr_lin(7)], ['', plr_lin(8)], ['D\tx\ty\n', 'P\t1\tshort\n'],
		[esc, plr_lin(9)], [plr_refs(10), esc], ['', 'P\t2\tno hex here\n'],
		[plr_refs(11) + plr_refs(12), plr_lin(11) + plr_lin(12)]]
	for c in cases {
		mut buf := [u8(9), 9]
		b.put_lin_record(mut buf, c[0], c[1])
		assert buf[2..] == pack_active_lin_record(c[0], c[1]), 'refs ${c[0].len} B, acts ${c[1].len} B'
	}
}
