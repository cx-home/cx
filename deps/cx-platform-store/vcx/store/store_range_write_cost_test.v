module store

import rand

// cx-platform-store#65 (write cost): once the declared range indexes followed
// every write, each single write merged its one entry into a fresh copy of the
// whole index — cell store-seat-131 (1,000,000 documents, three indexes) read
// write-1 at 28.4/s, p50 34.5 ms, against 54.6/s, 17.2 ms before. A tail of a
// few entries now goes in at its place, the ordered run moved in place; the
// order is the one a merge gives (stable: an earlier entry first on a tie).

fn rwc_sorted(n int) []NumEnt {
	mut a := []NumEnt{cap: n + 8}
	for i in 0 .. n {
		a << NumEnt{
			key: i64(i * 3)
			pos: u32(i)
		}
	}
	return a
}

fn rwc_cmp(a &NumEnt, b &NumEnt) int {
	if a.key != b.key {
		return if a.key < b.key { -1 } else { 1 }
	}
	return if a.pos < b.pos { -1 } else if a.pos > b.pos { 1 } else { 0 }
}

fn test_a_single_entry_goes_into_the_index_in_place() {
	mut a := rwc_sorted(100_000)
	a << NumEnt{
		key: 150
		pos: 100_000
	}
	before := a.data
	out := range_merge_tail_num(a, 100_000)
	assert out.len == 100_001
	assert out.data == before, 'a one-entry tail copied the whole index'
	assert out[50].key == 150 && out[51].key == 150 && out[51].pos == 100_000, 'the new entry follows the equal one'
}

fn test_inserting_a_short_tail_orders_as_the_merge_does() {
	for round in 0 .. 50 {
		n := 200 + round
		mut base := []NumEnt{}
		for i in 0 .. n {
			base << NumEnt{
				key: i64(rand.intn(400) or { 0 })
				pos: u32(i)
			}
		}
		base.sort_with_compare(rwc_cmp)
		k := 1 + rand.intn(range_insert_max) or { 0 }
		// distinct tail keys (the tail's own sort need not be stable); ties with
		// the ordered run stay, and the run's entry comes first
		mut keys := []int{len: 400, init: index}
		rand.shuffle(mut keys) or {}
		mut tail := []NumEnt{}
		for j in 0 .. k {
			tail << NumEnt{
				key: i64(keys[j])
				pos: u32(n + j)
			}
		}
		mut want := base.clone()
		want << tail
		want.sort_with_compare(rwc_cmp)
		mut arr := base.clone()
		arr << tail
		got := range_merge_tail_num(arr, n)
		assert got.map('${it.key}/${it.pos}') == want.map('${it.key}/${it.pos}'), 'round ${round}: k=${k}'
	}
}
