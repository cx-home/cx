module store

import rand

// store.md §10.1 (cx-platform-store#26): a commit's level encode orders its
// doc keys and alias names by byte order, equal keys in encode order
// (cold_sort_keyed). The order is total — (the 8 bytes after the keys' common
// prefix, the key, the encode position) — so the sort is free to be a radix
// sort over those 8 bytes with a compare only inside a run they tie in
// (cold_sort_by_pre), where it was a comparator-driven stable merge sort of
// every element: 80 of the committing thread's 670 samples in the store at
// 10,000,000 rows (box-2 bin/store-write-m/p26/s-late.txt, store ae386c8f).
// Red on the branch before it: there is no cold_sort_by_pre.

fn csr_reference(keys []string) []int {
	mut at := []int{len: keys.len, init: index}
	at.sort_with_compare(fn [keys] (a &int, b &int) int {
		if keys[*a] < keys[*b] {
			return -1
		}
		if keys[*b] < keys[*a] {
			return 1
		}
		return *a - *b
	})
	return at
}

fn csr_check(keys []string, what string) {
	mut idx := []ColdSortKey{cap: keys.len}
	for i, k in keys {
		idx << ColdSortKey{
			key: k
			at:  i
		}
	}
	cold_sort_keyed(mut idx)
	want := csr_reference(keys)
	assert idx.len == want.len
	for i in 0 .. want.len {
		assert idx[i].at == want[i], '${what}: position ${i} holds record ${idx[i].at} (${idx[i].key}), the byte order has ${want[i]} (${keys[want[i]]})'
		assert idx[i].key == keys[want[i]]
	}
}

fn test_the_level_sort_orders_as_the_byte_order_does_26() {
	rand.seed([u32(26), 57])
	// digests after a shared scheme, as doc keys are
	mut a := []string{}
	for _ in 0 .. 10_000 {
		a << 'sha2-256:' + rand.hex(64)
	}
	csr_check(a, 'digests')
	// counted names: the 8 bytes after the common prefix differ in their last bytes only
	mut b := []string{}
	for i in 0 .. 10_000 {
		b << 'orders/${(i * 7919) % 10_000:08}'
	}
	csr_check(b, 'counted names')
	// the 8 bytes tie for whole runs: the tail orders them
	mut c := []string{}
	for i in 0 .. 5_000 {
		c << 'k/${i % 7}xxxxxxxx/${rand.hex(6)}'
	}
	csr_check(c, 'tied 8 bytes')
	// equal keys keep their encode order
	mut d := []string{}
	for i in 0 .. 3_000 {
		d << 'same/${i % 11:04}'
	}
	csr_check(d, 'equal keys')
	// keys shorter than the 8 bytes, one a prefix of another, the empty key, bytes above 0x7f
	mut e := ['', 'a', 'ab', 'abc', 'a', 'b', 'ab\x00', 'ab\x01', 'ab\xff', 'ab\xffz', 'aa', 'abcdefgh', 'abcdefghi', 'abcdefg']
	for i in 0 .. 300 {
		e << 'a'.repeat(i % 12) + rand.hex(i % 5)
	}
	csr_check(e, 'short keys')
	// no common prefix at all, random bytes
	mut f := []string{}
	for _ in 0 .. 4_000 {
		f << rand.bytes(1 + rand.intn(20) or { 3 }) or { [u8(1)] }.bytestr()
	}
	csr_check(f, 'random bytes')
	// small inputs
	csr_check([]string{}, 'empty')
	csr_check(['x'], 'one')
	csr_check(['y', 'x'], 'two')
}

fn test_cold_sort_by_pre_orders_presorted_prefixes_26() {
	// cold_sort_by_pre orders by (pre, key, at); the prefixes are the caller's
	mut idx := []ColdSortKey{}
	n := 2_000
	for i in 0 .. n {
		idx << ColdSortKey{
			pre: u64((n - i) / 3) << 40 | u64(i % 5)
			key: 'k${(n - i) % 17:03}'
			at:  i
		}
	}
	mut want := idx.clone()
	want.sort_with_compare(cold_sort_key_cmp)
	cold_sort_by_pre(mut idx)
	for i in 0 .. n {
		assert idx[i].at == want[i].at, 'position ${i}: record ${idx[i].at}, the compare has ${want[i].at}'
		assert idx[i].pre == want[i].pre && idx[i].key == want[i].key
	}
}
