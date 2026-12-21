module store

import os

// cx-private#2037 LEVERS (switch CX_2037_CEVICT): a closed level's blocks
// leave the cold block cache at its close. Red before: a store whose levels
// are merged away keeps their blocks until the clock passes them, so a small
// store fills the cache's 32 MB bound with blocks no lookup reads again
// (W1 16 writers on the cache build: +15.4 MB of MALLOC_SMALL, cache-bytes
// 33.5 MB at exit for a store of 16,000 appends). A counter, not a timing.

const cev_levels = 20
const cev_live = 5
const cev_keys = 2_000

fn cev_key(lv int, k int) string {
	return 'ref/${'e'.repeat(40)}/${lv:04}/${k:06}'
}

fn cev_level(dir string, lv int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for k in 0 .. cev_keys {
		docs << ColdDoc{
			key:  cev_key(lv, k)
			root: []u8{len: 32, init: u8(k + index)}
		}
		als << ColdAlias{
			name:  'e/${lv:04}/${k:06}'
			value: cev_key(lv, k)
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'cev-${lv}')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

// cev_run opens the levels, reads every key of each (its blocks cached),
// closes all but the last `cev_live` (as merges do) and answers the cache's
// bytes then, above what it held before, and the live levels' file bytes.
fn cev_run(tag string) (i64, i64) {
	dir := os.join_path(os.temp_dir(), 'cx_cev_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	b0 := cold_cache_bytes()
	mut levels := []&ColdRefs{}
	for lv in 0 .. cev_levels {
		c := cev_level(dir, lv)
		assert c.im.cached, 'level ${lv} reads through the cache'
		for k in 0 .. cev_keys {
			assert c.doc_find(cev_key(lv, k)) >= 0
		}
		levels << c
	}
	full := cold_cache_bytes() - b0
	mut live := i64(0)
	for lv in 0 .. cev_levels {
		mut c := levels[lv]
		if lv < cev_levels - cev_live {
			c.close()
		} else {
			live += i64(os.file_size(os.join_path(dir, 'cev-${lv}')))
		}
	}
	held := cold_cache_bytes() - b0
	eprintln('cev ${tag}: ${cev_levels} levels read: cache ${full} B; after ${cev_levels - cev_live} closes: ${held} B (live levels ${live} B on disk)')
	for lv in cev_levels - cev_live .. cev_levels {
		mut c := levels[lv]
		c.close()
	}
	return held, live
}

fn test_a_closed_levels_blocks_leave_the_cache_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	oldc := cold_cevict_set(true)
	defer {
		cold_cache_set_mb(old)
		cold_cevict_set(oldc)
	}
	held, live := cev_run('on')
	assert held <= live, 'after the closes the cache holds only blocks of the live levels (${held} B held, live levels ${live} B)'
	// the dropped blocks were freed, not kept: the cache answers nothing for them
	assert cold_cevict_drops() > 0
}

fn test_the_switch_off_keeps_the_base_clock_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	oldc := cold_cevict_set(false)
	defer {
		cold_cache_set_mb(old)
		cold_cevict_set(oldc)
	}
	held, live := cev_run('off')
	assert held > 2 * live, 'CX_2037_CEVICT=0: a closed level blocks stay until the clock passes them (${held} B held, live ${live} B)'
}
