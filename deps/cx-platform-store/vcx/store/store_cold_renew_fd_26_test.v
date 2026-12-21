module store

import os

// The two tests of a kept image's renewal descriptor stand in a file of
// their own: the process-wide count of held descriptors (cold_fds_held) must
// start from what this file's own stores hold.

fn crfd_rss_kb() int {
	r := os.execute('ps -o rss= -p ${os.getpid()}')
	return r.output.trim_space().int()
}

// a capped level of `n` docs and `n` aliases, written to `dir` and mapped as
// a level is (cold_refs_open); keys and names long, so the image is large
// beside its key count
fn crfd_level(dir string, n int) &ColdRefs {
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
	path := os.join_path(dir, 'crfd-level')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

// store.md §10.1 "The stack filter", Memory (cx-platform-store#26): a level
// the stack keeps is renewed at every adopt, and the renewal maps from one
// descriptor the image holds for its life — opened at its first renewal,
// closed with the image — not from a path looked up and opened at every
// commit. Red on the branch before it: each renewal opened the image by its
// path (47 `open` and 54 `mmap` of the committing thread's 900 samples in the
// store at 10,000,000 rows; there is no cold_renew_opens to count them).
fn test_a_kept_level_renews_through_one_descriptor_it_holds_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	$if windows {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_sflt_renew_fd_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := crfd_level(dir, 60_000)
	img_kb := int(os.file_size(os.join_path(dir, 'crfd-level')) / 1024)
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crfd-level'], ['0']))
	opens0 := cold_renew_opens()
	held0 := cold_fds_held()
	base := crfd_rss_kb()
	mut kept_max := 0
	for _ in 0 .. 5 {
		lvl.im.ensure(0, lvl.im.body)
		store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crfd-level'], ['0']))
		kept := crfd_rss_kb() - base
		if kept > kept_max {
			kept_max = kept
		}
	}
	assert cold_renew_opens() - opens0 == 1, 'five renewals of one kept level opened its file ${cold_renew_opens() - opens0} times'
	assert cold_fds_held() - held0 == 1, 'the level holds one descriptor (${cold_fds_held() - held0})'
	// the renewal through the descriptor still drops the pages the batch read
	assert kept_max < img_kb / 4, 'after an adopt ${kept_max} KiB of the kept level stayed resident (a ${img_kb} KiB level)'
	// a walk's view of the image is a mapping of its own and holds no descriptor
	v := lvl.im.walk_view()
	assert cold_fds_held() - held0 == 1
	v.walk_end(lvl.im)
	pad := 'x'.repeat(200)
	for i in [0, 1, 777, 31_000, 59_999] {
		assert lvl.doc_find('ref/${pad}/${i:08}') >= 0
	}
	assert lvl.doc_find('ref/${pad}/${60_000:08}') < 0
	mut c := ms.cold
	c.close()
	assert cold_fds_held() == held0, 'the image closes its descriptor with its mapping'
}

// The descriptors the images hold are bounded for the process
// (cold_fd_max): a daemon with many stores and levels must not reach its
// descriptor limit. Past the bound a renewal opens the file, maps and closes
// it, as every renewal did before.
fn test_past_the_descriptor_bound_a_renewal_opens_and_closes_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	$if windows {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_sflt_renew_fdmax_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := crfd_level(dir, 2_000)
	// every kept level renewed at every adopt (the budget 0), whatever its
	// reads touched
	budget0 := cold_renew_budget_set(0)
	defer {
		cold_renew_budget_set(budget0)
	}
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crfd-level'], ['0']))
	mut taken := 0
	for cold_fd_take() {
		taken++
	}
	assert taken <= cold_fd_max()
	assert cold_fds_held() == cold_fd_max()
	opens0 := cold_renew_opens()
	for _ in 0 .. 3 {
		store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['crfd-level'], ['0']))
	}
	assert cold_renew_opens() - opens0 == 3, 'past the bound each renewal opens the file (${cold_renew_opens() - opens0})'
	assert cold_fds_held() == cold_fd_max(), 'and holds no descriptor'
	for _ in 0 .. taken {
		cold_fd_give()
	}
	pad := 'x'.repeat(200)
	assert lvl.doc_find('ref/${pad}/${1_999:08}') >= 0
	mut c := ms.cold
	c.close()
	assert cold_fds_held() == cold_fd_max() - taken
}
