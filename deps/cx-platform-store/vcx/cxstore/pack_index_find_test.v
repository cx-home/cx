module cxstore

import os
import crypto.sha256

// store.md §10.1: a segment's footer index is sorted by key and a content
// address is uniform, so a lookup first guesses where the key falls between
// the bounds it has narrowed to and reads about four records, not log2 of the
// count; a key set that is not uniform (named or keyed entries) is still found,
// at no more than a few reads past a bisection.

fn find_pack(tag string) string {
	return os.join_path(os.temp_dir(), 'cxpack_find_${tag}_${os.getpid()}.cxpack')
}

fn test_a_uniform_index_is_searched_in_a_few_reads() {
	path := find_pack('uniform')
	defer {
		os.rm(path) or {}
	}
	mut payloads := [][]u8{}
	for i in 0 .. 60000 {
		payloads << 'uniform ${i}'.bytes()
	}
	write_pack(path, payloads) or { panic(err) }
	r := parse_pack(os.read_bytes(path) or { panic(err) }) or { panic(err) }
	assert int(r.count) == 60000
	mut total := 0
	for i, p in payloads {
		k := object_name(p)
		at, reads := r.index_find_n(k)
		assert at >= 0, 'held key ${i} found'
		assert compare_bytes(r.data[r.index_off + at * 44..r.index_off + at * 44 + 32], k) == 0
		total += reads
		got := r.get(k) or { panic('get ${i}') }
		assert got == p
	}
	mean := f64(total) / f64(payloads.len)
	// a bisection of 60,000 records reads about 15
	assert mean < 6.0, 'a uniform index reads about four records a lookup (${mean:.2f})'
	for i in 0 .. 5000 {
		k := object_name('absent ${i}'.bytes())
		at, _ := r.index_find_n(k)
		assert at == -1
		assert !r.index_search(k)
	}
}

fn test_a_skewed_key_set_is_still_found() {
	path := find_pack('skew')
	defer {
		os.rm(path) or {}
	}
	// three clusters: keys sharing their leading eight bytes (zero), keys
	// crowded at the top of the range, and a few spread ones
	mut entries := []KeyedPayload{}
	for i in 0 .. 3000 {
		mut k := []u8{len: 32}
		d := sha256.sum('skew ${i}'.bytes())
		for j in 8 .. 32 {
			k[j] = d[j]
		}
		if i % 3 == 1 {
			for j in 0 .. 7 {
				k[j] = 0xff
			}
		} else if i % 3 == 2 {
			for j in 0 .. 8 {
				k[j] = d[j]
			}
		}
		entries << KeyedPayload{
			key:  k
			blob: 'blob ${i}'.bytes()
		}
	}
	write_pack_named(path, entries) or { panic(err) }
	r := parse_pack(os.read_bytes(path) or { panic(err) }) or { panic(err) }
	bisect := 13 // ceil(log2(3000)) + 1
	for i, e in entries {
		at, reads := r.index_find_n(e.key)
		assert at >= 0, 'skewed key ${i} found'
		assert reads <= bisect + pack_index_guesses, 'key ${i}: ${reads} reads'
		assert r.index_search(e.key)
	}
	mut held := map[string]bool{}
	for e in entries {
		held[e.key.hex()] = true
	}
	for i in 0 .. 3000 {
		mut k := entries[i].key.clone()
		k[31] ^= 0x01
		if k.hex() in held {
			continue
		}
		at, reads := r.index_find_n(k)
		assert at == -1, 'absent skewed key ${i}'
		assert reads <= bisect + pack_index_guesses
	}
}
