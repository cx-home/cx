module code

import cx
import os

// native_par_sink_unit_test.v — https://github.com/cx-home/cx-private/issues/2119 F1 'rows written
// in place' (design-private2119c, design addendum 3 section 4). A [par] map of bytes rows under
// [$bytes:concat ([?splice …])] made one block a row (mandelbrot 16,000: a 2,001-byte block in a
// 2,048-byte class, 16,000 of them) and the concat answered a part list of them. Now each worker's
// row pack writes into ONE image at slot i x len and the concat over the rows answers the image:
// one block, and the packs make no row-sized block. Read here as the workers do it — W workers,
// each running chunks of items in order, one native_bytes_pack a row through its own NIn holding
// the call's sink — then the concat over the rows in item order.

// the file write of test_a_slot_view_has_no_terminator_and_reads_as_serial needs its caps, as
// bytes_parts_unit_test's (with none the write answered an err and made no file: 'no file')
fn testsuite_begin() {
	caps_set_all()
}

const nps_rows = 64
const nps_workers = 4

// nps_vals: row Y's 2,000 values in [0, 255] (a 250B row is 250 of them; the rest unread)
fn nps_vals(y int, n int) []i64 {
	return []i64{len: n, init: i64((index * 7 + y * 13) % 256)}
}

// nps_pack: one row through native_bytes_pack's native arguments (the format string's header,
// the values' header) on NI
fn nps_pack(ni &NIn, format string, vals []i64) cx.Node {
	fh := [u64(format.len), u64(voidptr(format.str))]
	vh := [u64(vals.len), u64(voidptr(vals.data))]
	args := [u64(voidptr(fh.data)), u64(voidptr(vh.data))]
	tys := [&NTy{
		k: .str
	}, &NTy{
		k: .arr
	}]
	return native_bytes_pack(ni, unsafe { &u64(args.data) }, tys) or { panic('no pack') }
}

fn nps_ni(sink &NParSink) NIn {
	return NIn{
		arena: NArena{
			chunks: unsafe { native_no_u64s }
			spare:  unsafe { native_no_ptrs }
		}
		opqs:  unsafe { native_no_nodes }
		cg:    unsafe { native_no_caches }
		sink:  unsafe { sink }
	}
}

// NpsRow: one row's native arguments for native_bytes_pack (the format string's header, the
// values' header), made before the read's window
struct NpsRow {
mut:
	f    string
	fh   []u64
	vh   []u64
	args []u64
}

// nps_map runs the map of N rows on W workers, chunks of CH items claimed in turn (as kept threads
// claim them), row Y's format FMT(Y); the rows by item, and the bytes the PACKS allocated — every
// argument of a pack is made before the window, so it reads the rows' own blocks (the image, or a
// block a row) and nothing of this test's
fn nps_map(n int, w int, ch int, fmt fn (int) string) ([]cx.Node, i64) {
	sink := if native_par_sink_on() { new_par_sink(n, w) } else { unsafe { &NParSink(nil) } }
	mut nis := []NIn{}
	for _ in 0 .. w {
		nis << nps_ni(sink)
	}
	mut rows := []cx.Node{len: n}
	mut ins := [][]i64{len: n}
	mut rs := []NpsRow{len: n}
	tys := [&NTy{
		k: .str
	}, &NTy{
		k: .arr
	}]
	for y in 0 .. n {
		ins[y] = nps_vals(y, 250)
		f := fmt(y)
		cnt := f.all_before('B').int()
		rs[y].f = f
		rs[y].fh = [u64(f.len), u64(voidptr(f.str))]
		rs[y].vh = [u64(cnt), u64(voidptr(ins[y].data))]
		rs[y].args = [u64(voidptr(rs[y].fh.data)), u64(voidptr(rs[y].vh.data))]
		// the format's runs are read once a format (pack_runs_once keeps them): before the window
		if _ := pack_runs_once(f) {
		}
	}
	a0 := i64(gc_heap_usage().bytes_since_gc)
	mut k := 0
	for lo := 0; lo < n; lo += ch {
		hi := if lo + ch < n { lo + ch } else { n }
		mut ni := unsafe { &nis[k % w] }
		ni.slo = lo
		ni.shi = hi
		ni.sk = 0
		for y in lo .. hi {
			rows[y] = native_bytes_pack(ni, unsafe { &u64(rs[y].args.data) }, tys) or {
				panic('no pack')
			}
		}
		k++
	}
	a1 := i64(gc_heap_usage().bytes_since_gc)
	par_sink_release(sink)
	return rows, a1 - a0
}

fn nps_serial(n int, fmt fn (int) string) []u8 {
	mut out := []u8{}
	for y in 0 .. n {
		f := fmt(y)
		cnt := f.all_before('B').int()
		v := nps_vals(y, 2000)
		r := bytes_pack_ints(f, unsafe { &i64(v.data) }, cnt) or { panic('no serial pack') }
		out << (r.bytes_octets() or { panic('no octets') }).bytes()
	}
	return out
}

fn nps_one_len(y int) string {
	return '250B'
}

fn nps_mixed_len(y int) string {
	return if y % 5 == 3 { '200B' } else { '250B' }
}

fn test_the_concat_of_par_rows_is_one_block_and_rows_make_no_block() {
	defer {
		g_par_sink_mode = -1
	}
	for _ in 0 .. 3 {
		g_par_sink_mode = 1
		rows, alloc := nps_map(nps_rows, nps_workers, 5, nps_one_len)
		cat := bytes_concat_octets(rows) or { panic('no concat') }
		o := cat.bytes_octets() or { panic('no octets') }
		assert o.bytes() == nps_serial(nps_rows, nps_one_len), 'the rows written in place differ from serial'
		// one block: the concat's answer is the very block the rows were written into
		r0 := rows[0].bytes_octets() or { panic('no row octets') }
		assert o.str == r0.str, 'the concat copied the rows into a block of its own (no image)'
		// row-sized blocks bounded: every row is a slot of that block, end to end — no row made a
		// block of its own (today one 251-byte block a row)
		mut own := 0
		for y in 0 .. nps_rows {
			ro := rows[y].bytes_octets() or { panic('no row octets') }
			if ro.str != unsafe { r0.str + y * 250 } {
				own++
			}
		}
		assert own == 0, '${own} of ${nps_rows} rows made a block of their own'
		g_par_sink_mode = 0
		_, off := nps_map(nps_rows, nps_workers, 5, nps_one_len)
		println('native_par_sink: ${nps_rows} rows of 250 B: packs allocated ${alloc} B (sink, the image), ${off} B (CX_NATIVE_PAR_SINK=0)')
		if alloc >= 0 && off > 0 {
			assert alloc <= i64(nps_rows * 250) + 4096, 'the packs made ${alloc} B, more than one image'
			return
		}
	}
	assert false, 'no quiet read (a collection ran in every try)'
}

fn test_rows_of_another_length_answer_as_serial() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	rows, _ := nps_map(nps_rows, nps_workers, 7, nps_mixed_len)
	cat := bytes_concat_octets(rows) or { panic('no concat') }
	o := cat.bytes_octets() or { panic('no octets') }
	assert o.bytes() == nps_serial(nps_rows, nps_mixed_len), 'mixed-length rows differ from serial'
	// each row is its own value, unchanged by the other rows' writes
	for y in [0, 3, 8, 63] {
		v := nps_vals(y, 2000)
		f := nps_mixed_len(y)
		want := bytes_pack_ints(f, unsafe { &i64(v.data) }, f.all_before('B').int()) or {
			panic('x')
		}
		assert rows[y].bytes_octets() or { '' } == want.bytes_octets() or { 'x' }, 'row ${y} differs'
	}
	// the arm before answers the same
	g_par_sink_mode = 0
	rows0, _ := nps_map(nps_rows, nps_workers, 7, nps_mixed_len)
	cat0 := bytes_concat_octets(rows0) or { panic('no concat') }
	assert (cat0.bytes_octets() or { '' }) == o, 'CX_NATIVE_PAR_SINK=0 answers differently'
}

fn test_a_pack_past_its_chunk_keeps_its_own_block() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	sink := new_par_sink(4, 1)
	mut ni := nps_ni(sink)
	ni.slo = 0
	ni.shi = 2
	ni.sk = 0
	v := nps_vals(1, 2000)
	a := nps_pack(&ni, '250B', v[..250])
	b := nps_pack(&ni, '250B', v[..250])
	c := nps_pack(&ni, '250B', v[..250])
	ao := a.bytes_octets() or { '' }
	bo := b.bytes_octets() or { '' }
	co := c.bytes_octets() or { '' }
	assert ao == bo && bo == co, 'the three packs differ'
	assert unsafe { bo.str == ao.str + 250 }, "the second pack is not the chunk's second slot"
	assert co.str != unsafe { ao.str + 500 }, 'a pack past the chunk wrote a slot that is not its own'
	// a concat of only part of the image is not the image
	part := bytes_concat_octets([a, b]) or { panic('no concat') }
	assert (part.bytes_octets() or { '' }).str != ao.str, 'a concat of half the image answered the image'
}

// nps_kept: row Y of a sink map of N rows — the only value left of the map (the newest-image
// note let go too)
fn nps_kept(n int, y int) cx.Node {
	rows, _ := nps_map(n, nps_workers, 9, nps_one_len)
	C.atomic_store_ptr(unsafe { &g_par_sink_last }, unsafe { nil })
	return rows[y]
}

fn nps_churn() {
	mut junk := [][]u8{}
	for i in 0 .. 256 {
		junk << []u8{len: 4096, init: u8(0xEE ^ i)}
	}
	assert junk.len == 256
}

fn test_one_kept_row_keeps_the_image_alive() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	// 512 rows of 250 B: a 128 KB image, a large span of its own
	kept := nps_kept(512, 37)
	ko := kept.bytes_octets() or { panic('no octets') }
	$if vgc ? {
		assert vgc_noscan_probe(unsafe { voidptr(ko.str - 37 * 250) }), 'the image is not a pointer-free block'
	}
	for _ in 0 .. 3 {
		gc_collect()
		nps_churn()
	}
	v := nps_vals(37, 250)
	want := bytes_pack_ints('250B', unsafe { &i64(v.data) }, 250) or { panic('no pack') }
	assert (kept.bytes_octets() or { '' }) == (want.bytes_octets() or { 'x' }), 'the kept row changed after collections: its image was taken back'
}

fn test_a_slot_view_has_no_terminator_and_reads_as_serial() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	rows, _ := nps_map(16, nps_workers, 4, nps_one_len)
	C.atomic_store_ptr(unsafe { &g_par_sink_last }, unsafe { nil })
	y := 6
	r := rows[y]
	ro := r.bytes_octets() or { panic('no octets') }
	// the octet after the view is the next row's first, not a NUL
	nx := rows[y + 1].bytes_octets() or { panic('no octets') }
	assert unsafe { ro.str + 250 } == nx.str, 'row ${y} is not followed by row ${y + 1} in the image'
	v := nps_vals(y, 250)
	sv := bytes_pack_ints('250B', unsafe { &i64(v.data) }, 250) or { panic('no pack') }
	so := sv.bytes_octets() or { panic('no octets') }
	length := bytes_stdlib_builtin('bytes-length', [r]) or { panic('no length') }
	assert length.int_value() == 250, 'bytes-length of a slot view: ${length.int_value()}'
	sl := bytes_stdlib_builtin('bytes-slice', [r, cx.mk_int(240), cx.mk_int(260)]) or { panic('no slice') }
	assert (sl.bytes_octets() or { '' }) == so[240..250], 'bytes-slice past the view\'s end read past it'
	tl := bytes_stdlib_builtin('bytes-tail', [r, cx.mk_int(5)]) or { panic('no tail') }
	stl := bytes_stdlib_builtin('bytes-tail', [sv, cx.mk_int(5)]) or { panic('no tail') }
	assert (tl.bytes_octets() or { '' }) == (stl.bytes_octets() or { 'x' }), 'bytes-tail of a view'
	eq := bytes_stdlib_builtin('bytes-equals', [r, sv]) or { panic('no equals') }
	assert eq.bool_value(), 'bytes-equals: a slot view is not equal to the serial row'
	assert nodes_equal(r, sv), 'nodes_equal: a slot view is not equal to the serial row'
	hex := bytes_stdlib_builtin('bytes-to-hex', [r]) or { panic('no hex') }
	shex := bytes_stdlib_builtin('bytes-to-hex', [sv]) or { panic('no hex') }
	assert hex.string_value() == shex.string_value(), 'bytes-to-hex of a view'
	assert r.string_value() == sv.string_value(), 'the image rendered for a view differs'
	cat := bytes_stdlib_builtin('bytes-concat', [cx.mk_sequence_node(cx.SequenceNode{
		items: [bytes_node_of_octets('ab'.clone()), r, bytes_node_of_octets('z'.clone())]
	})]) or { panic('no concat') }
	assert (cat.bytes_octets() or { '' }) == 'ab' + so + 'z', 'a concat of a view with other parts'
	// io write-file-bytes of a view writes its 250 octets, not up to a NUL
	path := os.join_path(os.temp_dir(), 'cx-nps-view-${os.getpid()}.bin')
	defer {
		os.rm(path) or {}
	}
	io_stdlib_builtin('io-write-file-bytes', [cx.mk_string(path), r]) or { panic('no write') }
	got := os.read_file(path) or { panic('no file') }
	assert got == so, 'io write-file-bytes of a view wrote ${got.len} B'
}

// nps_big_pack: the first row of a sink map of N rows of 2,000 B packed on one worker — the pack
// that makes the image
fn nps_big_pack(n int) (&NParSink, cx.Node) {
	sink := new_par_sink(n, 1)
	mut ni := nps_ni(sink)
	ni.slo = 0
	ni.shi = n
	ni.sk = 0
	v := nps_vals(1, 2000)
	return sink, nps_pack(&ni, '2000B', v)
}

// nps_blocks: K blocks of 16 MB, answered (they outlive this call: the collector's, not a block
// the compiler's front frees at once)
fn nps_blocks(k int) []voidptr {
	mut keep := []voidptr{}
	for _ in 0 .. k {
		keep << unsafe { voidptr(str_buf_unfilled(16 * 1024 * 1024)) }
	}
	return keep
}

// condition (4) of design-private2119c's 13:52 RULING: the image's one allocation starts no
// collection inside the call — its sink holds the collector's trigger from that allocation to the
// call's end (V's gc_hold_trigger_mb / gc_release_trigger). Read on the collector's own cycle
// count: a 16 MB image made right after a collection (the trigger then a fraction of a small live
// heap over it), with a control — the same block made with no hold does start one.
fn test_the_image_allocation_starts_no_collection() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	nps_hold_read()
}

// nps_hold_read: the read of test_the_image_allocation_starts_no_collection (a function of its
// own: the collector's arm only)
fn nps_hold_read() {
	$if vgc ? {
		// warm: the format's runs, the pack's own small blocks
		_, w0 := nps_big_pack(4)
		assert (w0.bytes_octets() or { '' }).len == 2000
		gc_collect()
		h0 := g_par_sink_holds
		r0 := g_par_sink_releases
		c0 := gc_cycles()
		sink, row := nps_big_pack(8192)
		// the call's own small blocks after the image (1 MB of them)
		nps_churn()
		c1 := gc_cycles()
		ro := row.bytes_octets() or { panic('no octets') }
		assert ro.len == 2000 && unsafe { voidptr(ro.str) } == sink.img, 'the row is not slot 0 of a 16 MB image'
		println('native_par_sink: a 16 MB image: ${c1 - c0} collection(s) on its allocation, ${g_par_sink_holds - h0} hold(s)')
		assert c1 == c0, 'the image\'s allocation started ${c1 - c0} collection(s) inside the call'
		assert g_par_sink_holds == h0 + 1, 'the image held no trigger'
		// the call's end gives the trigger back, once
		par_sink_release(sink)
		par_sink_release(sink)
		assert g_par_sink_releases == r0 + 1, 'the trigger was given back ${g_par_sink_releases - r0} times'
		// control: with the trigger given back, a block of the image's size made with no hold
		// does start a collection (the read can see one)
		gc_collect()
		c2 := gc_cycles()
		keep := nps_blocks(4)
		nps_churn()
		c3 := gc_cycles()
		assert keep.len == 4 && !isnil(keep[3])
		assert c3 > c2, 'control: 64 MB of blocks with no hold started no collection (the read sees none)'
	} $else {
		println('native_par_sink: no pacing collector in this build; the hold is not read')
	}
}

// F1b: a spliced [par] map's items read from the native array straight into the literal's list
// (par_iter_items) are the items from_native's eager iterator holds, in order — and no other
// shape is read so
fn test_par_iter_items_are_the_iterators_items() {
	mut ni := nps_ni(unsafe { &NParSink(nil) })
	ni.opqs = [cx.mk_int(7), bytes_node_of_octets('ab'.clone()), cx.mk_string('z')]
	d := [u64(2), u64(0), u64(1), u64(9)]
	hdr := [u64(d.len), u64(voidptr(d.data))]
	t := &NTy{
		k:    .arr
		mark: native_par_iter_mark
		elem: &NTy{
			k: .opq
		}
	}
	its := ni.par_iter_items(u64(voidptr(hdr.data)), t) or { panic('no items') }
	back := ni.from_native(u64(voidptr(hdr.data)), t)
	assert back.is_iterator_node()
	want := iterate(back)
	assert its.len == 4 && want.len == 4
	for i in 0 .. 4 {
		assert nodes_equal(its[i], want[i]), 'item ${i} differs from the iterator\'s'
	}
	assert its[3].kind() == cx.mk_null().kind(), 'an index past the list is not null'
	// an array, a sequence of another mark, or a non-opaque element: not read so
	ta := &NTy{
		k:     .arr
		array: true
		mark:  native_par_iter_mark
		elem:  t.elem
	}
	if _ := ni.par_iter_items(u64(voidptr(hdr.data)), ta) {
		assert false, 'a shape that is no [par] map of opaque items was read so'
	}
	ts := &NTy{
		k:    .arr
		mark: seq_marker_name
		elem: t.elem
	}
	if _ := ni.par_iter_items(u64(voidptr(hdr.data)), ts) {
		assert false, 'a shape that is no [par] map of opaque items was read so'
	}
	ti := &NTy{
		k:    .arr
		mark: native_par_iter_mark
		elem: &NTy{
			k: .i64_
		}
	}
	if _ := ni.par_iter_items(u64(voidptr(hdr.data)), ti) {
		assert false, 'a shape that is no [par] map of opaque items was read so'
	}
}

// nps_site_answer: the word a worker's generated loop holds for ROW, the value NI's pack just
// made — what the loop's round end does (read in the kept C of the bar program's worker): the
// pack's answer is a value of NI's opaque list, and the 'opackh' site (NIn.opq_pack_held) takes
// the list back to the loop's held yields (L0 = the entry length + the yields the list holds)
// and answers the word: the index the value is put at again, or a sink row's handle
fn nps_site_answer(mut ni NIn, row cx.Node) u64 {
	t := &NTy{
		k: .opq
	}
	v := ni.to_native(row, t) or { panic('no opaque value') }
	return ni.opq_pack_held(ni.opqs.len - 1, v, t)
}

// F1b, the design table's row 'no views and no lists for a filled sink' (RULING
// design-private2119g 15:13 ET 12-05: 'a red that counts the list cells a filled-sink 16,000-row
// map allocates'), as far as it goes without a change of the generated loop: at the JOIN a
// worker's values that are slots of the call's image become HANDLES naming their slots
// (native_sink_tag) — the caller's list takes none of them, and from_native / the literal's read
// answer a handle as the slot's view. Then P7's two list cuts (RULING design-private2119g 16:45
// ET 12-05 (3)): (a) a worker's loop takes its yield's word from the host ('opackh',
// nps_site_answer), so a row written in place is a handle in the worker already and the
// workers' lists hold none; (b) the concat of the spliced map reads the joined array itself
// (sink_image_of_rows) and answers the image with no list made for the literal. Read as the
// workers and the join do it — 18 workers' NIns over one sink of 16,000 rows, chunks of 16
// claimed in turn, native_par_join_opqs over the answers, then the concat site's read of the
// joined array — counting the list cells: the workers' lists, the caller's list, the literal's
// list. Before F1b: 3 lists; with the join's handles 2; now 0.
fn test_a_filled_sinks_rows_join_as_handles_and_no_list_takes_a_value() {
	defer {
		g_par_sink_mode = -1
	}
	g_par_sink_mode = 1
	n := 16000
	w := 18
	ch := 16
	sink := new_par_sink(n, w)
	mut nis := []NIn{}
	for _ in 0 .. w {
		nis << nps_ni(sink)
	}
	mut d := []u64{len: n}
	mut spans := [][]i64{len: w}
	mut k := 0
	for lo := 0; lo < n; lo += ch {
		mut ni := unsafe { &nis[k % w] }
		ni.slo = lo
		ni.shi = lo + ch
		ni.sk = 0
		for y in lo .. lo + ch {
			row := nps_pack(ni, '250B', nps_vals(y, 250))
			d[y] = nps_site_answer(mut ni, row)
		}
		spans[k % w] << i64(lo)
		spans[k % w] << i64(lo + ch)
		k++
	}
	mut cells := 0
	mut outs := []&NParOut{}
	for i in 0 .. w {
		cells += nis[i].opqs.len
		outs << &NParOut{
			opqs:  nis[i].opqs
			sinks: nis[i].sinks_all()
			spans: spans[i]
		}
	}
	wcells := cells
	// the caller: no value of its own before the call, another sink already taken in
	other := new_par_sink(4, 1)
	mut ci := nps_ni(unsafe { &NParSink(nil) })
	assert ci.sink_id(other) == 0
	oa := [u64(n), u64(voidptr(d.data))]
	env := [u64(voidptr(oa.data))]
	assert native_par_join_opqs(mut ci, voidptr(env.data), n, 0, outs), 'the join refused the answers'
	// the caller's list takes ONE value for the sink it took in (its place in the list: a
	// trim back past it lets the sink go), none for a row
	assert ci.opqs.len == 1 && sink.jbase == 0 && other.jbase == -1, 'the caller\'s list holds ${ci.opqs.len} values after the join (the sink stands at ${sink.jbase})'
	crows := ci.opqs.len - 1
	cells += crows
	t := &NTy{
		k: .opq
	}
	hdr := [u64(n), u64(voidptr(d.data))]
	ta := &NTy{
		k:    .arr
		mark: native_par_iter_mark
		elem: t
	}
	assert ci.sinks_n() == 2, 'the caller took the sink in ${ci.sinks_n() - 1} times'
	// every answer is the view of its slot, read by from_native and by a read of the joined
	// array alike (the test's own read: no list of the program's)
	img := sink.img
	its := ci.par_iter_items(u64(voidptr(hdr.data)), ta) or { panic('no items') }
	assert its.len == n
	for y in 0 .. n {
		assert native_sink_tagged(d[y]) && (d[y] >> 32) & 0x3fffffff == 1 && d[y] & 0xffffffff == u64(y), 'row ${y}: not slot ${y} of the caller\'s sink 1'
		ro := its[y].bytes_octets() or { panic('row ${y}: a handle read as no bytes value') }
		assert unsafe { voidptr(ro.str) == voidptr(&u8(img) + y * 250) } && ro.len == 250, 'row ${y} is not the view of its slot'
	}
	for y in [0, 7, 4095, 15999] {
		r := ci.from_native(d[y], t)
		v := nps_vals(y, 250)
		want := bytes_pack_ints('250B', unsafe { &i64(v.data) }, 250) or { panic('no pack') }
		assert nodes_equal(r, want) && nodes_equal(its[y], want), 'row ${y} read from its handle differs from serial'
	}
	// rows out of order, or one short, are no image: the concat's path before reads them
	d[3], d[4] = d[4], d[3]
	if _ := ci.sink_image_of_rows(u64(voidptr(hdr.data)), ta) {
		assert false, 'rows out of their slots\' order answered the image'
	}
	d[3], d[4] = d[4], d[3]
	short := [u64(n - 1), u64(voidptr(d.data))]
	if _ := ci.sink_image_of_rows(u64(voidptr(short.data)), ta) {
		assert false, 'rows that do not cover the image answered it'
	}
	// the concat site's read of the joined array: the image, no list made for the literal —
	// read in the shape a spliced [par] map has (splice_par_map_as_array: [?to-array] of it)
	tarr := &NTy{
		k:     .arr
		array: true
		mark:  arr_marker_name
		elem:  t
	}
	mut lit := n
	a0 := g_par_sink_answers
	if cat := ci.sink_image_of_rows(u64(voidptr(hdr.data)), tarr) {
		o := cat.bytes_octets() or { panic('no octets') }
		assert voidptr(o.str) == img && o.len == n * 250, 'the concat of the handles\' rows is not the image'
		assert g_par_sink_answers == a0 + 1
		lit = 0
	}
	cells += lit
	println('native_par_sink: a filled sink of ${n} rows: ${cells} list cells (workers ${wcells}, caller ${crows}, the literal ${lit})')
	assert cells == 0, 'a filled sink of ${n} rows made ${cells} list cells (${cells / n} lists; workers ${wcells}, caller ${ci.opqs.len}, the literal ${lit}): its rows are values of a list, not handles of their slots'
	// the image is answered once: a second concat of the same rows reads them (and copies)
	if _ := ci.sink_image_of_rows(u64(voidptr(hdr.data)), ta) {
		assert false, 'the image was answered twice'
	}
	// a handle put again by a loop whose round began before the join (its list goes back to
	// 0, past the sink's place) is read as its row's value and put — and the sink leaves the
	// call's table with the trim: a program of many [par] calls in one run holds one image
	rw := ci.opq_pack_held(0, d[5], t)
	assert rw == 0 && ci.opqs.len == 1 && ci.sinks_n() == 1, 'a handle past its sink\'s scope: word ${rw}, ${ci.opqs.len} values, ${ci.sinks_n()} sinks'
	rv := ci.opqs[0].bytes_octets() or { panic('the row put again is no bytes value') }
	assert unsafe { voidptr(rv.str) == voidptr(&u8(img) + 5 * 250) } && rv.len == 250
	assert ci.from_native(d[6], t).kind() == cx.mk_null().kind(), 'a handle of a sink that left the table still reads a row'
	assert ci.sink_id(sink) == 1
	// a handle whose sink outlives the trim (the list goes back to 1, after the sink's
	// place) stays a handle, nothing put
	rk := ci.opq_pack_held(1, d[7], t)
	assert rk == d[7] && ci.opqs.len == 1 && ci.sinks_n() == 2
	// a handle of no sink of the call, or of a slot past the map, is no value
	assert ci.from_native(native_sink_handle(7, 0), t).kind() == cx.mk_null().kind()
	assert ci.from_native(native_sink_handle(1, i64(n)), t).kind() == cx.mk_null().kind()
	par_sink_release(sink)
}
