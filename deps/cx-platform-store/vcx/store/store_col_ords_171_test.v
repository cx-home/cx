module store

// cx-platform-store#171 piece C1: after A + B the #93 bar's serving heap still held the column
// cache's per-row document places (ColFill.ords, 4 bytes a row: 4.4 MB at the k2 load's 1.11 M
// rows). A visit gives rows their places in visit order, so a loaded table's places are runs
// that go up by one; the table keeps them as runs and falls back to the dense array when the
// runs are many (a document with several rows repeats its place; other tables' documents skip
// places). This test reads every row's place, the readers that find a row by its place (key_at,
// gone_doc_at, cols_firsts, first_element) and a delete's rows against a dense reference.
import cx
import rand

fn ord171_fill(name string) (&ColFill, &cx.Element) {
	d := cx.parse('[orders id=1 total=7 paid=true]') or { panic(err) }
	return col_fill_new(name), d.elements[0].element()
}

fn ord171_key(i int) string {
	return 'k171-${i}'
}

// ord171_check: every row's place, and the first row of each place, as the dense reference has
// them
fn ord171_check(t &ColFill, want []u32, wids []u64, named map[u64]string) {
	assert t.ords_len() == want.len
	for i, o in want {
		assert t.ord_at(i) == o, 'row ${i}'
	}
	mut seen := map[u32]bool{}
	for i, o in want {
		if o in seen {
			continue
		}
		seen[o] = true
		assert t.key_at(o, named) == named[wids[i]], 'place ${o}'
	}
}

fn test_a_sequential_load_keeps_its_places_in_64_kb_171() {
	mut t, e := ord171_fill('orders')
	n := 1_110_000
	mut want := []u32{cap: n}
	for i in 0 .. n {
		t.add_row(e, u64(i), u32(i), []u8{})
		want << u32(i)
	}
	t.seal()
	for i in [0, 1, 4095, 4096, 555_555, n - 1] {
		assert t.ord_at(i) == want[i]
	}
	assert t.ords_len() == n
	assert t.ords_bytes() <= 64 * 1024, 'ords ${t.ords_bytes()} B for ${n} rows'
}

fn test_skips_and_repeats_read_as_the_dense_places_171() {
	mut t, e := ord171_fill('orders')
	mut want := []u32{}
	mut wids := []u64{}
	mut named := map[u64]string{}
	mut place := u32(0)
	for d in 0 .. 50_000 {
		// every 11th place is another table's document (a skip); every 7th document has
		// three rows of this table (its place repeats)
		if d % 11 == 5 {
			place++
		}
		id := col_key_id(ord171_key(d))
		named[id] = ord171_key(d)
		rows := if d % 7 == 3 { 3 } else { 1 }
		for _ in 0 .. rows {
			t.add_row(e, id, place, []u8{})
			want << place
			wids << id
		}
		place++
	}
	t.seal()
	ord171_check(t, want, wids, named)
	// the place's rows, as cols_firsts reads them, and the first element's place
	assert t.first_element() or { u32(9999) } == want[0]
	assert t.cols_firsts(want[3 + 2]) != none
}

fn test_random_places_fall_back_and_read_as_dense_171() {
	mut t, e := ord171_fill('orders')
	rand.seed([u32(171), 93])
	mut want := []u32{}
	mut wids := []u64{}
	mut named := map[u64]string{}
	for d in 0 .. 20_000 {
		id := col_key_id(ord171_key(d))
		named[id] = ord171_key(d)
		o := rand.u32n(1 << 30) or { 0 }
		t.add_row(e, id, o, []u8{})
		want << o
		wids << id
	}
	t.seal()
	ord171_check(t, want, wids, named)
}

fn test_a_delete_takes_its_rows_and_keeps_every_other_place_171() {
	for shape in 0 .. 3 {
		mut t, e := ord171_fill('orders')
		rand.seed([u32(171), u32(shape)])
		mut want := []u32{}
		mut wids := []u64{}
		mut named := map[u64]string{}
		mut place := u32(0)
		for d in 0 .. 6_000 {
			id := col_key_id(ord171_key(d))
			named[id] = ord171_key(d)
			rows := if shape == 1 && d % 5 == 2 { 2 } else { 1 }
			if shape == 1 && d % 13 == 0 {
				place += 3
			}
			o := if shape == 2 { rand.u32n(1 << 30) or { 0 } } else { place }
			for _ in 0 .. rows {
				t.add_row(e, id, o, []u8{})
				want << o
				wids << id
			}
			place++
		}
		t.seal()
		t.standing = true
		// delete 400 documents at random places, the first and the last among them
		mut docs := [0, 5_999]
		for _ in 0 .. 398 {
			docs << rand.intn(6_000) or { 0 }
		}
		for d in docs {
			id := col_key_id(ord171_key(d))
			mut rows := 0
			for x in wids {
				if x == id {
					rows++
				}
			}
			if rows == 0 {
				continue
			}
			assert t.remove_rows(id, rows), 'shape ${shape} doc ${d}'
			for j := wids.len - 1; j >= 0; j-- {
				if wids[j] == id {
					wids.delete(j)
					want.delete(j)
				}
			}
		}
		ord171_check(t, want, wids, named)
		// the stand's deleted copies are found by place
		mut st := ColStand{}
		st.gone_ids << wids[10]
		st.gone << cx.mk_bool(true)
		assert st.gone_doc_at(t, want[10]) != none
		// and a row added after the deletes reads its place
		t.add_row(e, u64(1), place + 10, []u8{})
		assert t.ord_at(want.len) == place + 10
	}
}
