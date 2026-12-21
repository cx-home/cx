module store

// cx-private#2037 LEVERS P9X (C3), switch CX_2037_KIDX. Row W2 (64 writers,
// 10 M aggregates, the 32 MiB block cache full): an append fetched ~57 cold
// blocks (57.4 preads) while it held the store's write lock — ~7 walks of the
// levels a append, ~8-9 blocks a walk. A search below the memoized top of a
// level's sorted index read an index block for the probe's record offset AND
// the record's block to compare its key, at every probe; the records sit in
// insertion order, so each probe's record is a block of its own. With 8
// order-preserving bytes of the key (past the index's common prefix) beside
// each offset, the search compares in the index and reads a record only when
// those 8 bytes are equal: about one record block for a key the level holds
// and none for one it does not. Measured here: one refs level of 120,000 doc
// keys (sha2-256 addresses) and 120,000 alias names, and one lineage segment
// of 120,000 stream heads, 10,000 present and 10,000 absent keys each (the
// absent ones all pass the level's own filter, so each is a search).
import cxstore
import os
import rand

const kx_n = 120_000
const kx_probes = 10_000

fn kx_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15 + 0x1234567:016x}'.repeat(4)
}

// the kit's shapes (kits/s2037/w2/base-cx2): a level's aliases mix journal
// heads and entries, a segment's stream keys mix aliases/… and docs/…
fn kx_alias(i int) string {
	return if i % 2 == 0 {
		'cx-journal/head/t2037/s/a${i / 2:07}'
	} else {
		'cx-journal/entry/t2037/s/a${i / 2:07}/1'
	}
}

fn kx_head(i int) string {
	return if i % 2 == 0 { 'aliases/' + kx_alias(i) } else { 'docs/' + kx_addr(i) }
}

fn kx_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_kidx_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn kx_refs_level(dir string) &ColdRefs {
	mut docs := []ColdDoc{cap: kx_n}
	mut als := []ColdAlias{cap: kx_n}
	for i in 0 .. kx_n {
		docs << ColdDoc{
			key:  kx_addr(i)
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  kx_alias(i)
			value: kx_addr(i)
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'kx-refs')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	return cold_refs_open(path, sum) or { panic(err) }
}

fn kx_lin_seg(dir string) &LinCold {
	mut heads := map[string]i64{}
	for i in 0 .. kx_n {
		heads[kx_head(i)] = i64(i + 1)
	}
	img := lin_encode(LinActs{}, heads)
	path := os.join_path(dir, 'kx-lin')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	return lin_cold_open(path, sum) or { panic(err) }
}

struct KxRead {
	rec f64 // record blocks fetched a lookup
	idx f64 // index blocks fetched a lookup
}

fn kx_per(d KidxCounts, n int) KxRead {
	return KxRead{
		rec: f64(d.fetch_rc) / f64(n)
		idx: f64(d.fetch_ix) / f64(n)
	}
}

fn test_a_cold_search_reads_about_one_record_block_and_two_index_blocks_2037() {
	kidx_switch_reset()
	dir := kx_dir('a')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut l := kx_refs_level(dir)
	assert l.im.cached, 'the level is read through the block cache'
	kidx_count_on(true)
	defer {
		kidx_count_on(false)
	}
	mut rng := rand.new_default()
	rng.seed([u32(2037), 3])
	// the memoized top fills on the first lookups
	for _ in 0 .. 3000 {
		i := rng.intn(kx_n) or { 0 }
		assert l.doc_find(kx_addr(i)) >= 0
		assert l.alias_find(kx_alias(i)) >= 0
	}
	// present doc keys
	mut b := kidx_counts()
	for _ in 0 .. kx_probes {
		i := rng.intn(kx_n) or { 0 }
		assert l.doc_find(kx_addr(i)) >= 0
	}
	dp := kx_per(kidx_counts().minus(b), kx_probes)
	// absent doc keys that pass the level's filter
	mut absent := []string{}
	mut j := kx_n
	for absent.len < kx_probes {
		k := kx_addr(j)
		j++
		kd := cxstore_digest(k)
		if l.filter_has(l.dfo, cold_key_hash(k, kd)) {
			absent << k
		}
	}
	b = kidx_counts()
	for k in absent {
		assert l.doc_find(k) < 0
	}
	da := kx_per(kidx_counts().minus(b), kx_probes)
	// aliases
	b = kidx_counts()
	for _ in 0 .. kx_probes {
		i := rng.intn(kx_n) or { 0 }
		assert l.alias_find(kx_alias(i)) >= 0
	}
	ap := kx_per(kidx_counts().minus(b), kx_probes)
	mut aabs := []string{}
	j = 0
	for aabs.len < kx_probes {
		k := kx_alias(j % kx_n) + 'x${j}'
		j++
		if l.filter_has(l.afo, cold_name_hash(k)) {
			aabs << k
		}
	}
	b = kidx_counts()
	for k in aabs {
		assert l.alias_find(k) < 0
	}
	aa := kx_per(kidx_counts().minus(b), kx_probes)
	println('P9X kidx=${kidx_on()} doc present rec ${dp.rec:.3f} idx ${dp.idx:.3f} | absent rec ${da.rec:.3f} idx ${da.idx:.3f} | alias present rec ${ap.rec:.3f} idx ${ap.idx:.3f} | absent rec ${aa.rec:.3f} idx ${aa.idx:.3f}')
	l.close()
	assert dp.rec <= 1.2, 'doc present: ${dp.rec:.3f} record blocks a lookup'
	assert da.rec <= 0.1, 'doc absent: ${da.rec:.3f} record blocks a lookup'
	assert dp.idx <= 2.0 && da.idx <= 2.0, 'doc: ${dp.idx:.3f} / ${da.idx:.3f} index blocks a lookup'
	assert ap.rec <= 1.2, 'alias present: ${ap.rec:.3f} record blocks a lookup'
	assert aa.rec <= 0.1, 'alias absent: ${aa.rec:.3f} record blocks a lookup'
	assert ap.idx <= 2.0 && aa.idx <= 2.0, 'alias: ${ap.idx:.3f} / ${aa.idx:.3f} index blocks a lookup'
}

fn test_a_lineage_head_search_reads_about_one_record_block_2037() {
	kidx_switch_reset()
	dir := kx_dir('l')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := kx_lin_seg(dir)
	assert c.im.cached
	kidx_count_on(true)
	defer {
		kidx_count_on(false)
	}
	mut rng := rand.new_default()
	rng.seed([u32(2037), 4])
	for _ in 0 .. 3000 {
		i := rng.intn(kx_n) or { 0 }
		assert c.head(kx_head(i)) == i64(i + 1)
	}
	mut b := kidx_counts()
	for _ in 0 .. kx_probes {
		i := rng.intn(kx_n) or { 0 }
		assert c.head(kx_head(i)) == i64(i + 1)
	}
	hp := kx_per(kidx_counts().minus(b), kx_probes)
	// absent: new stream keys (a new alias's first act asks each segment for
	// its head). The limit of 8 bytes: a key that extends a present one by
	// more than 8 bytes past its run's prefix (docs/<address> + a suffix)
	// ties with it and reads that record.
	mut abs := []string{}
	mut j := kx_n
	for abs.len < kx_probes {
		k := kx_head(j)
		j++
		if cold_filter_has(c.im, c.fo, cold_name_hash(k)) {
			abs << k
		}
	}
	b = kidx_counts()
	for k in abs {
		assert c.head(k) == 0
	}
	ha := kx_per(kidx_counts().minus(b), kx_probes)
	println('P9X kidx=${kidx_on()} lineage head present rec ${hp.rec:.3f} idx ${hp.idx:.3f} | absent rec ${ha.rec:.3f} idx ${ha.idx:.3f}')
	c.close()
	assert hp.rec <= 1.2, 'head present: ${hp.rec:.3f} record blocks a lookup'
	assert ha.rec <= 0.1, 'head absent: ${ha.rec:.3f} record blocks a lookup'
	assert hp.idx <= 2.0 && ha.idx <= 2.0, 'head: ${hp.idx:.3f} / ${ha.idx:.3f} index blocks a lookup'
}

fn cxstore_digest(k string) []u8 {
	return cxstore.address_digest(k) or { []u8{} }
}
