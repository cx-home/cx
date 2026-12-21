module store

import os

// cx-private#2037 (W2 open, cause 3): see store_sfilt_merged_2037_test.v.
// (store_stack_filter_test.v's sft_level / sflt_key: a test file builds alone)
fn sfc_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { 'sha2-256:' + '${u64(k) * 0x9e3779b97f4a7c15:016x}'.repeat(4) }
}

fn sfc_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  sfc_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sfc_key(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, 'sft-${seed}') or { panic(err) }
}

fn sfc_stack(cap int, seeds []int, sizes []int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for i, sd in seeds {
		levels << sfc_level(sd, sizes[i])
		names << 'sft-${sd}'
		sums << '${sd}'
	}
	return cold_stack_of(levels, names, sums)
}

// a clean close writes the filter when the names it records differ from the
// last image's, not only when it grew: a merge that drops a covered level and
// caps one new level leaves the count where the last write left it
fn test_a_clean_close_writes_the_filter_when_its_names_changed_at_the_same_count_2037() {
	cap := 512
	mut a := sfc_stack(cap, [0, 1, 2, 3, 4, 5], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap / 2 + 6, 40])
	defer {
		a.close()
	}
	a.sfilt_cover(cap)
	root := os.join_path(os.temp_dir(), 'cx_sfc_2037_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mut af := a.sfilt
	sfilt_write(mut af, root, cxpack_sfilt_prefix)
	assert !sfilt_close_due(a.sfilt), 'nothing changed since the write'
	mut b := sfc_stack(cap, [0, 1, 2, 3, 6, 7], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap - 40, 30])
	defer {
		b.close()
	}
	b.sfilt = a.sfilt
	b.sfilt_cover(cap)
	assert b.sfilt.covered.len == 5
	assert sfilt_close_due(b.sfilt), 'level 4 left and level 6 came: the image names a list the next open cannot use'
}
