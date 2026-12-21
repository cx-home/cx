module store

import cxstore
import os
import sync.stdatomic

// cx-private#2037 (W2 open, cause 3): every reopen of the W2 store rebuilt
// both stack filters (sfilt_open_at was 73 % of jrn_open's samples on a store
// closed a minute before). A level counted capped (2 * size >= cap) still
// merges while the group's sum stays under the cap (the checkpoint's top
// merge, store_columnar_merge_group), so a covered level can leave the stack.
// The filter's covered list only grew: it kept the merged-away name, so the
// digest an image records named no prefix of the capped levels at the next
// open, and the open walked every capped level's keys again. The bits a
// merged-away level set stay (a superset is never a false negative); the
// names an image records are the stack's capped levels, in stack order.

// (store_stack_filter_test.v's sft_level / sflt_key: a test file builds alone)
fn sfm_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { 'sha2-256:' + '${u64(k) * 0x9e3779b97f4a7c15:016x}'.repeat(4) }
}

fn sfm_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  sfm_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sfm_key(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, 'sft-${seed}') or { panic(err) }
}

fn sfm_stack(cap int, seeds []int, sizes []int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for i, sd in seeds {
		levels << sfm_level(sd, sizes[i])
		names << 'sft-${sd}'
		sums << '${sd}'
	}
	return cold_stack_of(levels, names, sums)
}

// cx-private#2037 L2 (landing defaults): this test reads the Bloom image
// (CXSFLT01, sfilt_encode / sfilt_decode / sfilt_open), the store's image only
// with CX_2037_SFPREC=0 — so it pins that switch set; its twin below reads
// the stored precise table (SFPREC + SFSMALL, the default since L2)
fn sfm_pin(prec string, small string) []string {
	prev := [os.getenv('CX_2037_SFPREC'), os.getenv('CX_2037_SFSMALL')]
	os.setenv('CX_2037_SFPREC', prec, true)
	os.setenv('CX_2037_SFSMALL', small, true)
	return prev
}

fn test_a_capped_level_merged_away_leaves_the_image_usable_at_the_next_open_2037() {
	envp := sfm_pin('0', '0')
	defer {
		sfm_pin(envp[0], envp[1])
	}
	cap := 512
	// five capped levels and a small top
	mut a := sfm_stack(cap, [0, 1, 2, 3, 4, 5], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap / 2 + 6, 40])
	defer {
		a.close()
	}
	a.sfilt_cover(cap)
	assert a.sfilt_covered() == 5
	// the checkpoint merges the newest capped level (4) with the top (5) into
	// one level under the cap (6), and a new small top lands (7)
	mut b := sfm_stack(cap, [0, 1, 2, 3, 6, 7], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap - 40, 30])
	defer {
		b.close()
	}
	b.sfilt = a.sfilt
	b.sfilt_cover(cap)
	assert b.sfilt_covered() == 5
	capped := b.names[..5].clone()
	assert b.sfilt.covered == capped, 'the names the filter records are the capped levels in stack order: ${b.sfilt.covered}'
	// the image a write lands opens against the capped levels as they stand
	img := sfilt_encode(b.sfilt)
	f := sfilt_decode(img, capped) or {
		panic('the image after a merge of a capped level names no prefix of ${capped}')
	}
	assert f.covered.len == 5
	// and at the store-level open: read, not rebuilt, every capped key held
	root := os.join_path(os.temp_dir(), 'cx_sfm_2037_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mut bf := b.sfilt
	sfilt_write(mut bf, root, cxpack_sfilt_prefix)
	got := sfilt_open(root, capped, b.levels[..5])
	assert !got.rebuilt, 'the open rebuilt the filter from the levels'
	for li, sd in [0, 1, 2, 3, 6] {
		n := if li < 4 { cap / 2 + 10 - li } else { cap - 40 }
		for i in 0 .. n {
			k := sfm_key(sd * 1_000_000 + i)
			assert sfilt_has(got, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} })), 'level ${sd}: ${k}'
		}
	}
}

// the twin under the landing defaults: the precise table's covered names are
// the capped levels in stack order after the merge, and the stored table it
// writes opens against them — taken, no key hashed — every lookup as the
// stack without a filter
fn test_a_capped_level_merged_away_leaves_the_stored_table_usable_sfsmall_2037() {
	envp := sfm_pin('1', '1')
	defer {
		sfm_pin(envp[0], envp[1])
	}
	cap := 512
	mut a := sfm_stack(cap, [0, 1, 2, 3, 4, 5], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap / 2 + 6, 40])
	defer {
		a.close()
	}
	a.sfilt_cover(cap)
	assert a.sfilt_covered() == 5
	assert a.sfilt.pt != unsafe { nil }, 'the precise table'
	mut b := sfm_stack(cap, [0, 1, 2, 3, 6, 7], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap - 40, 30])
	defer {
		b.close()
	}
	b.sfilt = a.sfilt
	b.sfilt_cover(cap)
	assert b.sfilt_covered() == 5
	capped := b.names[..5].clone()
	assert b.sfilt.covered == capped, 'the names the table records are the capped levels in stack order: ${b.sfilt.covered}'
	root := os.join_path(os.temp_dir(), 'cx_sfm_sfs_2037_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mut bf := b.sfilt
	sfilt_write(mut bf, root, cxpack_sfilt_prefix)
	sfilt_bg_wait()
	mut c := sfm_stack(cap, [0, 1, 2, 3, 6, 7], [cap / 2 + 10, cap / 2 + 9, cap / 2 + 8,
		cap / 2 + 7, cap - 40, 30])
	defer {
		c.close()
	}
	k0 := stdatomic.load_u64(&g_sfp_key_scans)
	sfilt_adopt_at(root, cxpack_sfilt_prefix, cap, unsafe { nil }, c)
	scans := stdatomic.load_u64(&g_sfp_key_scans) - k0
	assert c.sfilt != unsafe { nil } && !c.sfilt.rebuilt, 'the open walked the levels (${g_sfs_reject_why})'
	assert scans == 0, 'the open hashed ${scans} keys'
	assert c.sfilt_covered() == 5
	for li, sd in [0, 1, 2, 3, 6] {
		n := if li < 4 { cap / 2 + 10 - li } else { cap - 40 }
		for i := 0; i < n; i += 3 {
			k := sfm_key(sd * 1_000_000 + i)
			c.sfilt_off = true
			lv0, rec0 := c.doc_lookup(k, c.levels.len)
			c.sfilt_off = false
			lv1, rec1 := c.doc_lookup(k, c.levels.len)
			assert lv1 >= 0 && [lv1, rec1] == [lv0, rec0], 'level ${sd}: ${k}'
		}
	}
}
