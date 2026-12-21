module cxstore

// https://github.com/cx-home/cx-platform-store/issues/212: an object of the active log's index
// costs its key and 17 bytes, not its key and 32: a document is stored as one object an
// element, so a sync run's 47 index segments of 256 entries put 12,518 objects in the index.

fn lie_key(i int, n int) []u8 {
	mut k := []u8{len: n}
	mut x := u64(i) * 2654435761 + 12345
	for j in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		k[j] = u8(x >> 33)
	}
	// distinct whatever the length
	for j in 0 .. 4 {
		if j < n {
			k[j] = u8(i >> (8 * j))
		}
	}
	return k
}

@[noinline]
fn lie_fill(n int, klen int) &LogIndex {
	mut x := &LogIndex{}
	for i in 0 .. n {
		assert x.add(lie_key(i, klen), ActiveLoc{ off: i64(i) * 5_000_000_000, len: i })
	}
	return x
}

@[noinline]
fn lie_live() i64 {
	gc_collect()
	gc_collect()
	return i64(gc_heap_usage().total_bytes)
}

fn test_an_index_entry_costs_its_key_and_17_bytes_212() {
	$if !vgc ? {
		return
	}
	n := 12_518
	b0 := lie_live()
	x := lie_fill(n, 34)
	held := lie_live() - b0
	slots := i64(x.slots.len) * 4
	per := f64(held - slots) / f64(n)
	println('index 212: ${n} objects hold ${held} B, ${slots} of it the table; ${per:.1f} B an object without it')
	assert x.len() == n
	// 34 key bytes + 17, and at most one part-filled chunk of each kind (6.5 B an object here)
	assert per < 60.0, 'an object costs ${per:.1f} B beside the table'
}

fn test_keys_of_every_length_are_found_212() {
	mut x := LogIndex{}
	lens := [1, 2, 31, 32, 33, 34, 253, 254, 255, 256, 257, 4096, 65530, 65531, 65534, 65535, 65536,
		65537, 70_000, 200_000]
	mut keys := [][]u8{}
	for r in 0 .. 3 {
		for i, l in lens {
			k := lie_key(1 + r * 100 + i, l)
			if l < 3 && r > 0 {
				continue
			}
			keys << k
		}
		// small ones between, so that chunks fill and turn over
		for i in 0 .. 3000 {
			keys << lie_key(1000 + r * 3000 + i, 34)
		}
	}
	for i, k in keys {
		assert x.add(k, ActiveLoc{ off: i64(i) << 33, len: i * 3 }), 'key ${i} (${k.len} B) was not added'
		assert !x.add(k, ActiveLoc{ off: 1, len: 1 }), 'key ${i} was added twice'
	}
	assert x.len() == keys.len
	for i, k in keys {
		at := x.find(k) or { panic('key ${i} (${k.len} B) not found') }
		assert at == i
		assert x.key(i) == k, 'key ${i} (${k.len} B) reads back wrong'
		l := x.loc(i)
		assert l.off == i64(i) << 33 && l.len == i * 3
	}
	assert !x.has(lie_key(999_999, 34))
	assert !x.has([]u8{})
	// a prefix and an extension of a held key are other keys
	assert !x.has(keys[5][..33])
	mut more := keys[5].clone()
	more << u8(0)
	assert !x.has(more)
}
