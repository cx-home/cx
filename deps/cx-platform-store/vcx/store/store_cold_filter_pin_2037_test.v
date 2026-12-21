module store

import os

// cx-private#2037 LEVERS C1 (piece P1X, switch CX_2037_C1): a probe of a
// cached level's filter takes no shard lock and copies no 4 KiB block. On the
// cache build 27 % of W2's append wall was __psynch_mutexwait under
// ColdCacheShard_copy_hit < ColdImage_cblock < cold_filter_has: every level a
// 'maybe' walk probes is a scratch miss, so each probe is one shard lock round
// and one block copy. Green: each level's filter is pinned (off the collector
// heap) on its first probe and read with no lock after; the pinned bytes are
// counted and released with the level. CX_2037_C1=0 restores the base path.
// A counter, not a timing.

const cfp_levels = 120
const cfp_keys = 2_000
const cfp_threads = 64
const cfp_rounds = 20

fn cfp_key(lv int, k int) string {
	return 'ref/${'q'.repeat(24)}/${lv:04}/${k:06}'
}

fn cfp_level(dir string, lv int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for k in 0 .. cfp_keys {
		docs << ColdDoc{
			key:  cfp_key(lv, k)
			root: []u8{len: 32, init: u8(k + index)}
		}
		als << ColdAlias{
			name:  'a/${lv:04}/${k:06}'
			value: cfp_key(lv, k)
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'cfp-${lv}')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

// one prober: every level in turn (a 'maybe' walk's order), a key each level
// holds and one none holds; answers the held keys a filter ruled out (0)
fn cfp_probe(levels []&ColdRefs, t int) int {
	mut wrong := 0
	for r in 0 .. cfp_rounds {
		k := (t * 131 + r * 977) % cfp_keys
		for lv in 0 .. levels.len {
			c := levels[lv]
			if !c.filter_has(c.dfo, cold_key_hash(cfp_key(lv, k), []u8{})) {
				wrong++
			}
			c.filter_has(c.dfo, cold_key_hash('absent/${t}/${r}/${lv}', []u8{}))
		}
	}
	return wrong
}

fn cfp_run(levels []&ColdRefs) (f64, int) {
	l0 := cold_cache_locks()
	mut ths := []thread int{}
	for t in 0 .. cfp_threads {
		ths << spawn cfp_probe(levels, t)
	}
	wrong := ths.wait()
	mut w := 0
	for x in wrong {
		w += x
	}
	probes := f64(cfp_threads * cfp_rounds * levels.len * 2)
	return f64(cold_cache_locks() - l0) / probes, w
}

fn cfp_open(dir string) []&ColdRefs {
	mut levels := []&ColdRefs{}
	for lv in 0 .. cfp_levels {
		c := cfp_level(dir, lv)
		assert c.im.cached, 'level ${lv} reads through the cache'
		levels << c
	}
	return levels
}

fn test_a_filter_probe_takes_no_shard_lock_once_the_level_is_warm_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	oldc1 := cold_c1_set(true)
	defer {
		cold_cache_set_mb(old)
		cold_c1_set(oldc1)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cfp_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p0 := cold_filter_pinned_bytes()
	mut levels := cfp_open(dir)
	// warm: one probe of each level's filter
	for lv in 0 .. levels.len {
		c := levels[lv]
		assert c.filter_has(c.dfo, cold_key_hash(cfp_key(lv, 0), []u8{}))
	}
	per, wrong := cfp_run(levels)
	pinned := cold_filter_pinned_bytes() - p0
	eprintln('cfp: ${cfp_threads} threads x ${levels.len} levels: ${per:.3f} shard lock rounds a filter probe, ${pinned} filter bytes pinned')
	assert wrong == 0, 'a filter never rules out a key its level holds (${wrong})'
	assert per <= 0.01, 'a warm filter probe takes no shard lock (${per:.3f} lock rounds a probe)'
	// bounded and counted: every level's doc filter, about 10 bits a key
	assert pinned > 0 && pinned <= i64(cfp_levels) * (cfp_keys * 2 * 2 + 4096), 'pinned filter bytes counted (${pinned})'
	for mut c in levels {
		c.close()
	}
	assert cold_filter_pinned_bytes() == p0, 'the pinned filters are released with their levels (${cold_filter_pinned_bytes() - p0} left)'
}

fn test_the_switch_off_restores_the_locked_probe_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	oldc1 := cold_c1_set(false)
	defer {
		cold_cache_set_mb(old)
		cold_c1_set(oldc1)
	}
	dir := os.join_path(os.temp_dir(), 'cx_cfp0_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p0 := cold_filter_pinned_bytes()
	mut levels := cfp_open(dir)
	per, wrong := cfp_run(levels)
	eprintln('cfp off: ${per:.3f} shard lock rounds a filter probe')
	assert wrong == 0
	assert per >= 0.5, 'CX_2037_C1=0: the base path, a lock round a probe (${per:.3f})'
	assert cold_filter_pinned_bytes() == p0, 'nothing pinned with the switch off'
	for mut c in levels {
		c.close()
	}
}
