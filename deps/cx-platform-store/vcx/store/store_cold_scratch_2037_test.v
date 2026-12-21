module store

import os

// cx-private#2037 DESIGN-2037 addendum 4, M1 (B): a cached level's lookup
// reads each block it lands on ONCE into its thread's scratch and searches
// there — no shard lock per accessor (u16 / u32 / u64 / cmp), no heap copy
// per compare. Red before: every accessor is its own lock round + copy and
// cmp / text allocate (~54 lock rounds and ~18 allocations a level searched,
// review of box-p-ce2bw).

const cscr_n = 1 << 16

fn cscr_level(dir string, name string) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	pad := 'p'.repeat(40)
	for k in 0 .. cscr_n {
		docs << ColdDoc{
			key:  'ref/${pad}/${k:08}'
			root: []u8{len: 32, init: u8(k + index)}
		}
		als << ColdAlias{
			name:  'a/${pad}/${k:08}'
			value: 'ref/${pad}/${k:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, name)
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

fn test_a_cached_lookup_locks_once_a_block_and_allocates_nothing_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := cscr_level(dir, 'cscr-0')
	defer {
		c.close()
	}
	assert c.im.cached, 'the level reads through the cache'
	pad := 'p'.repeat(40)
	keys := []int{len: 2_000, init: (index * 7919) % cscr_n}
	// warm: the blocks the lookups land on are cached
	for k in keys {
		assert c.doc_find('ref/${pad}/${k:08}') >= 0
		assert c.alias_find('a/${pad}/${k:08}') >= 0
	}
	dk := keys.map('ref/${pad}/${it:08}')
	ak := keys.map('a/${pad}/${it:08}')
	l0 := cold_cache_locks()
	a0 := cold_cache_allocs()
	f0 := cold_cache_fetches()
	for i in 0 .. keys.len {
		assert c.doc_find(dk[i]) >= 0
		assert c.alias_find(ak[i]) >= 0
	}
	locks := f64(cold_cache_locks() - l0) / f64(2 * keys.len)
	allocs := cold_cache_allocs() - a0
	fetches := f64(cold_cache_fetches() - f0) / f64(2 * keys.len)
	eprintln('cscr: a lookup over 2^16 records: ${locks:.1f} lock rounds, ${fetches:.1f} block fetches, ${allocs} cached copies in ${2 * keys.len} lookups')
	// a binary search over 2^16 lands on <= 17 index words + 17 records: 34
	// blocks at most, each locked once
	assert locks <= 34.0, 'a lookup takes a shard lock per block it lands on, not per accessor (${locks:.1f})'
	assert allocs == 0, 'a lookup copies nothing to the heap (${allocs})'
}

// M1 (D): past the process's descriptor budget a cached level holds no
// descriptor and maps nothing — it reads each block it misses by open, pread,
// close (RocksDB's table cache, bounded); red before: it mapped for life.
fn test_past_the_fd_budget_a_cached_level_maps_nothing_and_reads_by_open_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	oldmax := g_cold_fd_max
	g_cold_fd_max = cold_fds_held() + 1
	defer {
		cold_cache_set_mb(old)
		g_cold_fd_max = oldmax
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_fd_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	m0 := cold_mapped_image_bytes()
	mut a := cscr_level(dir, 'cscr-a')
	mut b := cscr_level(dir, 'cscr-b')
	defer {
		a.close()
		b.close()
	}
	assert a.im.cached && b.im.cached, 'both levels read through the cache'
	assert cold_mapped_image_bytes() == m0, 'no level maps its file'
	assert cold_fds_held() <= g_cold_fd_max, 'the held descriptors stay in the budget'
	assert b.im.fdless, 'the level past the budget holds no descriptor'
	r0 := cold_fdless_reads()
	pad := 'p'.repeat(40)
	for k in [0, 777, 30_000, cscr_n - 1] {
		rec := b.doc_find('ref/${pad}/${k:08}')
		assert rec >= 0
		assert b.doc_root_at(rec) == []u8{len: 32, init: u8(k + index)}
	}
	assert cold_fdless_reads() > r0, 'its blocks were read by open, pread, close'
}

// review item 3: a lowered cold-cache-mb evicts down to it at once
fn test_a_lowered_cold_cache_bound_evicts_at_once_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_trim_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := cscr_level(dir, 'cscr-t')
	defer {
		c.close()
	}
	pad := 'p'.repeat(40)
	for k in 0 .. 4_000 {
		assert c.doc_find('ref/${pad}/${(k * 16):08}') >= 0
	}
	assert cold_cache_bytes() > 1024 * 1024, 'the lookups filled the cache past 1 MiB (${cold_cache_bytes()})'
	cold_cache_set_mb(1)
	assert cold_cache_bytes() <= 1024 * 1024, 'a bound lowered to 1 MiB holds at once (${cold_cache_bytes()})'
}

// M1 (C): a scan (the stack filter's key walk, a merge) reads its level
// through a private buffer — no mapping, and the shared cache is neither
// filled nor evicted by it; red before: cached_view mapped the whole file.
fn test_a_scan_reads_a_private_buffer_maps_nothing_and_leaves_the_cache_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_scan_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := cscr_level(dir, 'cscr-s')
	defer {
		c.close()
	}
	pad := 'p'.repeat(40)
	for k in 0 .. 500 {
		assert c.doc_find('ref/${pad}/${(k * 97):08}') >= 0
	}
	m0 := cold_mapped_image_bytes()
	cb := cold_cache_bytes()
	e0 := stdatomic_evicts()
	v0 := g_cold_view_reads
	mut mapped_max := i64(0)
	h := sfilt_refs_hashes(c)
	assert h.len == c.size()
	mapped_max = cold_mapped_image_bytes() - m0
	assert mapped_max == 0, 'the scan mapped ${mapped_max} bytes'
	assert g_cold_view_reads > v0, 'the scan read its blocks into its own buffer'
	assert cold_cache_bytes() == cb, 'the scan left the shared cache as it was (${cb} -> ${cold_cache_bytes()})'
	assert stdatomic_evicts() == e0, 'the scan evicted nothing'
}

fn stdatomic_evicts() u64 {
	return g_cold_evicts
}

// M1 (B1), 2037h 12:53: the top of each index's binary search is memoized
// per image — the first 10 levels' positions keep an order-preserving 8-byte
// key prefix (past the index's common prefix) — and the last probes share one
// index block in the scratch: a lookup over 2^16 records fetches <= 9 blocks
// after warm-up (red before: ~32), and answers as the search does over hits,
// misses, equal-prefix and out-of-prefix keys.
fn test_a_warm_lookup_fetches_at_most_9_blocks_a_level_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_memo_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := cscr_level(dir, 'cscr-m')
	defer {
		c.close()
	}
	pad := 'p'.repeat(40)
	keys := []int{len: 3_000, init: (index * 7919 + 13) % cscr_n}
	for k in keys {
		assert c.doc_find('ref/${pad}/${k:08}') >= 0
		assert c.alias_find('a/${pad}/${k:08}') >= 0
	}
	dk := keys.map('ref/${pad}/${it:08}')
	ak := keys.map('a/${pad}/${it:08}')
	f0 := cold_cache_fetches()
	a0 := cold_cache_allocs()
	for i in 0 .. keys.len {
		assert c.doc_find(dk[i]) >= 0
		assert c.alias_find(ak[i]) >= 0
	}
	fetches := f64(cold_cache_fetches() - f0) / f64(2 * keys.len)
	eprintln('cscr memo: a warm lookup over 2^16 records: ${fetches:.2f} block fetches')
	assert fetches <= 9.0, 'a warm lookup fetches <= 9 blocks a level (${fetches:.2f})'
	assert cold_cache_allocs() == a0, 'a warm lookup copies nothing to the heap'
	// misses: past either end, between keys, an equal prefix with more after
	// it, a shorter key, and keys outside the index's common prefix
	for k in ['ref/${pad}/${cscr_n:08}', 'ref/${pad}/00012345x', 'ref/${pad}/0001234',
		'ref/${pad}/', 'ref/', 'a', 'zzz', 'ref/${pad}/00000000\x00', 'ref/${pad}/-1'] {
		assert c.doc_find(k) == -1, 'a miss: `${k}`'
		assert c.alias_find(k.replace('ref/', 'a/')) == -1, 'an alias miss: `${k}`'
	}
	for k in [0, 1, 255, 256, 4095, 32_768, cscr_n - 2, cscr_n - 1] {
		rec := c.doc_find('ref/${pad}/${k:08}')
		assert rec >= 0 && c.doc_key_at(rec) == 'ref/${pad}/${k:08}', 'a hit: ${k}'
		arec := c.alias_find('a/${pad}/${k:08}')
		assert arec >= 0 && c.alias_name_at(arec) == 'a/${pad}/${k:08}', 'an alias hit: ${k}'
	}
}

// M1 (B1): a cached lineage segment's head index is memoized the same way —
// every head answers its position, a miss answers 0
fn test_a_cached_lineage_head_search_is_memoized_and_answers_right_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cscr_lin_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut heads := map[string]i64{}
	for i in 0 .. 5_000 {
		heads['refs/streams/s${i * 3:06}'] = i64(i + 1)
	}
	mut img := lin_encode(LinActs{}, heads)
	path := os.join_path(dir, 'lin-m')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	mut c := lin_cold_open(path, sum) or { panic(err) }
	defer {
		c.close()
	}
	assert c.im.cached, 'the segment reads through the cache'
	for _ in 0 .. 2 {
		for i in 0 .. 5_000 {
			assert c.head('refs/streams/s${i * 3:06}') == i64(i + 1)
			assert c.head('refs/streams/s${i * 3 + 1:06}') == 0
		}
	}
	assert c.hm != 0, 'a big cached head index is memoized by its first lookup'
	assert c.head('refs/') == 0
	assert c.head('zzz') == 0
	assert c.head('refs/streams/s000000x') == 0
}
