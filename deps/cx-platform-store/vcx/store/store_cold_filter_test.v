module store

import cxstore
import os

fn cft_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn cft_level(from int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in from .. from + n {
		docs << ColdDoc{
			key:  cft_addr(i)
			root: []u8{len: 32, init: u8(i)}
		}
		// a plain doc key beside the addresses: stored as text, not a digest
		if i % 10 == 0 {
			docs << ColdDoc{
				key:  'ref/${i}'
				root: []u8{len: 32, init: u8(i + 1)}
			}
		}
		als << ColdAlias{
			name:  'orders/${i}'
			value: cft_addr(i)
		}
	}
	return cold_refs_mem(cold_refs_encode(docs, als, [][]string{}), 'level-${from}') or {
		panic(err)
	}
}

// store.md §10.1 Refs images (cx-platform-store#26): each level image carries
// a Bloom filter over its doc keys and one over its alias names, written with
// the image and read through the mapped path; an address hashes as its digest
// however the image stores it, and a filter never rules out a key its level
// holds.
fn test_a_level_filter_never_rules_out_a_key_the_level_holds() {
	mut c := cft_level(0, 5000)
	defer {
		c.close()
	}
	assert c.dfo > 0 && u64(c.im.u64(c.dfo)) >= u64(c.ndocs * cold_filter_bits_per_key), 'the image carries its doc filter'
	assert c.afo > 0 && u64(c.im.u64(c.afo)) >= u64(c.nalias * cold_filter_bits_per_key), 'the image carries its alias filter'
	for i in 0 .. 5000 {
		k := cft_addr(i)
		assert c.filter_has(c.dfo, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} })), k
		assert c.doc_find(k) >= 0, k
		assert c.filter_has(c.afo, cold_name_hash('orders/${i}')), 'orders/${i}'
		assert c.alias_value_at(c.alias_find('orders/${i}')) == k
		if i % 10 == 0 {
			assert c.doc_root_at(c.doc_find('ref/${i}')) == []u8{len: 32, init: u8(i + 1)}
		}
	}
}

// ... and it rules out about 99 % of the keys the level does not hold: a
// lookup tests the filter before it searches the level (10 bits a key, 7
// probes, about 1 % searched anyway)
fn test_a_level_filter_rules_out_the_keys_the_level_lacks() {
	mut c := cft_level(0, 5000)
	defer {
		c.close()
	}
	mut passed_d := 0
	mut passed_a := 0
	for i in 100_000 .. 120_000 {
		k := cft_addr(i)
		if c.filter_has(c.dfo, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} })) {
			passed_d++
		}
		if c.filter_has(c.afo, cold_name_hash('orders/${i}')) {
			passed_a++
		}
		assert c.doc_find(k) == -1
		assert c.alias_find('orders/${i}') == -1
	}
	assert passed_d < 400, '${passed_d} of 20000 absent keys passed the doc filter'
	assert passed_a < 400, '${passed_a} of 20000 absent names passed the alias filter'
}

// a stack past the merge cap reads the levels top-down: every key answers
// from the level that holds it, and a key no level holds answers none
fn test_a_stack_of_filtered_levels_answers_every_key_from_its_level() {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. 6 {
		levels << cft_level(l * 1000, 1000)
		names << 'level-${l}'
		sums << '${l}'
	}
	mut s := cold_stack_of(levels, names, sums)
	defer {
		s.close()
	}
	for i in 0 .. 6000 {
		lv, rec := s.doc_lookup(cft_addr(i), s.levels.len)
		assert lv == i / 1000 && rec >= 0, 'key ${i}: level ${lv}'
		assert s.alias_value('orders/${i}') or { '' } == cft_addr(i)
	}
	lv, _ := s.doc_lookup(cft_addr(9999), s.levels.len)
	assert lv == -1
	assert !s.alias_has('orders/9999')
}

// store.md §10.1 (cx-platform-store#15 with #26): the open of a level image
// with filters still reads only the trailer, the block table and the header
// block — the filter block's tag and offsets are in the header block, and a
// filter's blocks are checked at their first probe
fn test_a_filtered_level_opens_on_its_header_block_alone() {
	path := os.join_path(os.temp_dir(), 'cx_cft_${os.getpid()}.img')
	defer {
		os.rm(path) or {}
	}
	img := cft_level(0, 5000).im.data.clone()
	os.write_file_array(path, img) or { panic(err) }
	mut c := cold_refs_open(path, ckpt_sum(img)) or { panic(err) }
	defer {
		c.close()
	}
	assert c.dfo > 0 && c.afo > 0
	assert c.im.block_ok(0)
	mut checked := 0
	for b in 0 .. c.im.nb {
		if unsafe { c.im.okp[b] } == 1 {
			checked++
		}
	}
	assert checked == 1, '${checked} of ${c.im.nb} blocks read at the open'
	assert c.doc_find(cft_addr(17)) >= 0
}

// store.md §10.1 Refs images, the blocked form (cx-platform-store#17): a
// filter written now carries the blocked mark on its bit count, and every
// probe of a key falls in one 512-bit block, so a probe of a level reads one
// 64-byte block of it
fn cft_filter_image(hashes []u64, flat bool) &ColdImage {
	mut b := []u8{len: 8}
	if flat {
		cft_flat_filter_put(mut b, hashes)
	} else {
		cold_filter_put(mut b, hashes)
	}
	cold_seal_image(mut b)
	return cold_image_mem(b, 'filter') or { panic(err) }
}

fn cft_hash(i int) u64 {
	return cold_name_hash('orders/${i}')
}

fn test_a_filter_is_written_in_the_blocked_form_and_a_key_probes_one_block() {
	for i in 0 .. 200 {
		im := cft_filter_image([cft_hash(i)], false)
		// the filter at 8: its bit count with the mark, then its words
		w := u64(im.u64(8))
		assert w & cold_filter_blocked != 0, 'the blocked mark'
		m := w & ~cold_filter_blocked
		assert m == 512, 'one key: one block of 512 bits (${m})'
		mut blocks := map[int]bool{}
		mut bits := 0
		for k in 0 .. int(m / 64) {
			x := u64(im.u64(16 + 8 * k))
			if x != 0 {
				blocks[k / 8] = true
				for j in 0 .. 64 {
					if x & (u64(1) << j) != 0 {
						bits++
					}
				}
			}
		}
		assert blocks.len == 1, 'every probe of key ${i} in one block'
		assert bits >= 1 && bits <= cold_filter_probes
		assert cold_filter_has(im, 8, cft_hash(i))
	}
	// 5,000 keys: the probes of each fall in one block of the filter's ten
	// (10 bits a key); never a held key ruled out, about 1 % of absent ones let through
	mut held := []u64{}
	for i in 0 .. 50_000 {
		held << cft_hash(i)
	}
	im := cft_filter_image(held, false)
	assert u64(im.u64(8)) & ~cold_filter_blocked == u64((50_000 * cold_filter_bits_per_key + 511) / 512 * 512)
	for h in held {
		assert cold_filter_has(im, 8, h)
	}
	mut passed := 0
	for i in 1_000_000 .. 1_100_000 {
		if cold_filter_has(im, 8, cft_hash(i)) {
			passed++
		}
	}
	assert passed < 1_300, '${passed} of 100000 absent keys passed (1.3 % or fewer)'
	// an empty filter rules out nothing and is a bit count of 0
	e := cft_filter_image([]u64{}, false)
	assert e.u64(8) == 0
	assert cold_filter_has(e, 8, cft_hash(1))
}

// a filter without the mark — the flat form an image written before the
// blocked form carries — is still read: it never rules out a key it holds and
// rules out about 99 % of the rest
fn cft_flat_filter_put(mut b []u8, hashes []u64) {
	m := u64(hashes.len * cold_filter_bits_per_key + 63) & ~u64(63)
	mut words := []u64{len: int(m / 64)}
	for h in hashes {
		d := (h >> 32) | (h << 32) | 1
		mut x := h
		for _ in 0 .. cold_filter_probes {
			bit := x % m
			words[int(bit >> 6)] |= u64(1) << (bit & 63)
			x += d
		}
	}
	cold_put_u64(mut b, i64(m))
	for w in words {
		cold_put_u64(mut b, i64(w))
	}
}

fn test_a_flat_filter_written_before_the_blocked_form_is_still_read() {
	mut held := []u64{}
	for i in 0 .. 20_000 {
		held << cft_hash(i)
	}
	im := cft_filter_image(held, true)
	assert u64(im.u64(8)) & cold_filter_blocked == 0
	for h in held {
		assert cold_filter_has(im, 8, h)
	}
	mut passed := 0
	for i in 1_000_000 .. 1_040_000 {
		if cold_filter_has(im, 8, cft_hash(i)) {
			passed++
		}
	}
	assert passed < 600, '${passed} of 40000 absent keys passed the flat filter'
}
