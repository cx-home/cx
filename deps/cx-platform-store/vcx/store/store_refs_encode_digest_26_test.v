module store

import cxstore

// https://github.com/cx-home/cx-platform-store/issues/26 (store-put profile, w26 2M on box-2,
// store 8d7c298): a put-docs commit's refs level encode was 759 of put-docs' 6,391 main-thread
// samples, and half of it read address text: each doc key was parsed into its digest twice (once
// for its field, once for the filter) and each alias value once, each parse a fresh 32-byte
// array (dpk_is_address 139 + dpk_put_digest 100 + address_digest 15 + their allocations). The
// encode now reads each address once, straight into the image, and hashes the filter from the
// stored digest: it allocates no digest per record. The image is the one it wrote before.

fn red_addr(i int) string {
	mut h := []u8{len: 32}
	for k in 0 .. 32 {
		h[k] = u8((i * 131 + k * 17 + (i >> 8) * 7) & 0xff)
	}
	// the index's own bytes lead, so no two indexes name the same address
	h[0] = u8(i & 0xff)
	h[1] = u8((i >> 8) & 0xff)
	h[2] = u8((i >> 16) & 0xff)
	h[3] = u8((i >> 24) & 0xff)
	return cxstore.address_of_digest(h, 0)
}

// a doc root is a 32-byte digest in a refs level (doc_root_at reads 32 bytes)
fn red_root(a int, b int) []u8 {
	mut r := []u8{len: 32}
	r[0] = u8(a & 0xff)
	r[1] = u8(b & 0xff)
	r[2] = 7
	r[3] = 9
	return r
}

fn red_level(n int, with_kd bool) ([]ColdDoc, []ColdAlias) {
	mut docs := []ColdDoc{cap: n}
	mut als := []ColdAlias{cap: n}
	for i in 0 .. n {
		k := red_addr(i)
		kd := if with_kd { cxstore.address_digest(k) or { []u8{} } } else { []u8{} }
		docs << ColdDoc{
			key:  k
			root: red_root(i, i >> 8)
			kd:   kd
		}
		v := red_addr(i + 1_000_000)
		vd := if with_kd { cxstore.address_digest(v) or { []u8{} } } else { []u8{} }
		als << ColdAlias{
			name:  'name-${i}'
			value: v
			vd:    vd
		}
	}
	return docs, als
}

fn test_a_level_encode_allocates_no_digest_per_record() {
	n := 20_000
	docs, als := red_level(n, false)
	_ := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, n, n)
	a0 := gc_total_allocated()
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, n, n)
	a1 := gc_total_allocated()
	spent := i64(a1 - a0)
	// the image's buffer (its capacity: the head + 130 B a doc + 140 B an alias) and the
	// encoder's tables: an offset, a sort key and a filter hash a record (8 + 32 + 8 B), the
	// filter's words; 24 B a record over that, for the allocator's rounding — and nothing a
	// digest
	bar := i64(cold_refs_head4 + n * 130 + n * 140) + i64(2 * n) * (48 + 24)
	assert spent <= bar, 'encoding ${n} docs + ${n} aliases (address keys and values) allocated ${spent} B, bar ${bar} B (${f64(spent - bar) / f64(2 * n):.1f} B a record over); image ${img.len} B'
}

// the image does not depend on whether the caller handed over the digests, and a key that is
// almost an address (an upper-case digit, a bad digit, one digit short or long) stays text
fn test_the_encoded_level_is_the_same_image_and_reads_back() {
	n := 300
	d0, a0 := red_level(n, false)
	d1, a1 := red_level(n, true)
	mut docs := d0.clone()
	near := [red_addr(7).to_upper().replace('SHA2-256:', 'sha2-256:'),
		red_addr(8)[..72] + 'g', red_addr(9)[..72], red_addr(10) + '0', 'plain-key']
	for i, k in near {
		docs << ColdDoc{
			key:  k
			root: red_root(i, 1)
		}
	}
	mut docs1 := d1.clone()
	docs1 << docs[n..]
	erased := [[red_addr(5000), 'gone'], ['not-an-address', 'tomb']]
	dead := [red_addr(6000), 'dead-text']
	img0 := cold_refs_encode_level(docs, a0, erased, dead, ['da'], n + near.len, n)
	img1 := cold_refs_encode_level(docs1, a1, erased, dead, ['da'], n + near.len, n)
	assert img0 == img1
	mut c := cold_refs_mem(img0, 'red-level') or { panic(err) }
	for i, d in docs {
		rec := c.doc_find(d.key)
		assert rec >= 0, 'doc ${i} ${d.key}'
		assert c.doc_key_at(rec) == d.key
		assert c.doc_root_at(rec) == d.root
		assert (c.doc_kd_at(rec).len == 32) == (i < n)
	}
	for a in a0 {
		rec := c.alias_find(a.name)
		assert rec >= 0
		assert c.alias_value_at(rec) == a.value
		assert c.alias_vd_at(rec).len == 32
	}
	assert c.doc_find(red_addr(n + 1)) < 0
	assert c.doc_dead(red_addr(6000))
	assert c.doc_dead('dead-text')
	er := c.erased() or { panic(err) }
	assert er == erased
	c.close()
}
