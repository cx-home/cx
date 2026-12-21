module store

import os

// cx-platform-store#26 (store.md §10.1 Memory): a kept level is renewed at an
// adopt only once the pages the store's lookups touched since the last
// renewal pass a budget — the remap of every kept level at every commit was
// the committing thread's cost at 10,000,000 rows (mmap of the renewals ~2 %
// of a put-docs call and the next batch's cold reads faulting the pages back,
// box-p-swq1p s-10l), where a batch reads a few pages of most levels. The
// resident set stays bounded by the budget, not by the levels' age. A level
// read past the budget is renewed as before
// (test_an_adopt_renews_a_kept_level_so_the_pages_lookups_touched_leave_the_resident_set_26).
// Red on the branch before it: the adopt after a 64 KiB read renewed the
// level (its first renewal opened the file: cold_renew_opens +1).

fn crb_level(dir string, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	pad := 'x'.repeat(200)
	for i in 0 .. n {
		docs << ColdDoc{
			key:  'ref/${pad}/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${pad}/${i:08}'
			value: 'ref/${pad}/${i:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'crb-level')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

fn test_an_adopt_leaves_a_kept_level_a_batch_barely_read_as_it_is_mapped_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	$if windows {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_crb_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := crb_level(dir, 60_000)
	img_kb := int(os.file_size(os.join_path(dir, 'crb-level')) / 1024)
	assert img_kb > 20_000, 'the level image is large (${img_kb} KiB)'
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crb-level'], ['0']))
	opens0 := cold_renew_opens()
	// a batch's lookups read a few pages of the level
	for _ in 0 .. 3 {
		lvl.im.ensure(0, 64 * 1024)
		store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crb-level'], ['0']))
	}
	assert cold_renew_opens() - opens0 == 0, 'three adopts after 64 KiB reads of a ${img_kb} KiB level renewed it (${cold_renew_opens() - opens0} opens of its file)'
	// a read past the budget: the next adopt renews it
	lvl.im.ensure(0, lvl.im.body)
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crb-level'], ['0']))
	assert cold_renew_opens() - opens0 == 1, 'the adopt after a read of the whole level renewed it once (${cold_renew_opens() - opens0})'
	pad := 'x'.repeat(200)
	for i in [0, 1, 777, 31_000, 59_999] {
		assert lvl.doc_find('ref/${pad}/${i:08}') >= 0
	}
	mut c := ms.cold
	c.close()
}

// The touched count is of distinct pages: a page the batch's lookups read a
// thousand times is one page toward the budget. Red on fa5606d5: each read
// counted its pages again, so 10,000 lookups a batch passed the budget at
// every commit and every kept level was still remapped (box-p-sws2 10M: x
// 566,027 vs main 567,827 rows/s, won 1 of 3).
fn test_a_page_read_again_counts_once_toward_the_renewal_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	$if windows {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_crb2_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := crb_level(dir, 60_000)
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crb-level'], ['0']))
	opens0 := cold_renew_opens()
	for _ in 0 .. 3 {
		for _ in 0 .. 1000 {
			lvl.im.ensure(0, 64 * 1024)
		}
		store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crb-level'], ['0']))
	}
	assert cold_renew_opens() - opens0 == 0, 'adopts after the same 64 KiB read 1000 times renewed the level (${cold_renew_opens() - opens0} opens)'
	mut c := ms.cold
	c.close()
}

// The descriptors held for renewals are bounded by the process's own limit
// (a quarter of RLIMIT_NOFILE, 64 to 4,096), not by 64: at 10,000,000 rows
// the store keeps more than 64 levels and segments, and each renewal past
// the 64th opened the image by its path (box-p-sws1p s-10l: 21 of the 47
// cold_remap samples in fopen). Red on fa5606d5: cold_fd_max was the
// constant 64.
fn test_the_renewal_descriptors_scale_with_the_process_limit_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	$if windows {
		return
	}
	lim := cold_fd_soft_limit()
	want := if lim / 4 < 64 { 64 } else if lim / 4 > 4096 { 4096 } else { int(lim / 4) }
	assert cold_fd_max() == want, 'the renewal descriptor bound is ${cold_fd_max()} under a limit of ${lim} (want ${want})'
}
