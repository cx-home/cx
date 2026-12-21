module store

import os
import rand

// cx-private#2037 row W2, DESIGN-2037 slice M1: a cold level's point lookups
// read their 4 KiB checked blocks by pread into ONE bounded block cache
// (`cold-cache-mb`, 32 by default) and touch no mapping. Through a mapping,
// every page a first touch's lookups read stayed resident until the next
// renewal: W2's max RSS was 2,754 MB against a 505 MB footprint, ~2.2 GB of it
// the cold packs' mapped pages (vmmap, 324-326 regions). Red before M1: the
// images map their files (cold_mapped_image_bytes > 0) and there is no cache.
//
// The images and the process-wide cache are shared by this file's tests:
// they run in one process, one after the other.

fn ccache_level(dir string, l int, n int) (&ColdRefs, string, string) {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	pad := 'p'.repeat(40)
	for i in 0 .. n {
		k := l * n + i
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
	name := 'ccache-${l}'
	path := os.join_path(dir, name)
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }, name, sum
}

fn ccache_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_ccache_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// the answers of K lookups over the stack: doc roots and alias values of keys
// in random levels, some absent
fn ccache_answers(s &ColdStack, levels int, n int, seed u32) []string {
	mut r := rand.new_default()
	r.seed([seed, u32(7)])
	pad := 'p'.repeat(40)
	mut out := []string{}
	for _ in 0 .. 3_000 {
		k := r.intn(levels * n + n / 10) or { 0 }
		root := s.doc_root('ref/${pad}/${k:08}') or { []u8{} }
		out << root.hex()
		out << s.alias_value('a/${pad}/${k:08}') or { '-' }
	}
	return out
}

const ccache_levels = 6
const ccache_n = 8_000

fn test_point_lookups_read_through_the_bounded_cache_and_map_nothing_2037() {
	$if windows {
		return
	}
	// the mapped mode's answers first (cold-cache-mb 0: the images map their files)
	old := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(old)
	}
	dm := ccache_dir('m')
	defer {
		os.rmdir_all(dm) or {}
	}
	mut lm := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. ccache_levels {
		c, nm, sm := ccache_level(dm, l, ccache_n)
		lm << c
		names << nm
		sums << sm
	}
	mapped0 := cold_mapped_image_bytes()
	assert mapped0 > 0, 'the mapped mode maps its images'
	mut sm := cold_stack_of(lm, names, sums)
	want := ccache_answers(sm, ccache_levels, ccache_n, 11)
	sm.close()
	// cached: a 1 MiB cache, far under the levels' bytes
	cold_cache_set_mb(1)
	dc := ccache_dir('c')
	defer {
		os.rmdir_all(dc) or {}
	}
	base := cold_mapped_image_bytes()
	mut lc := []&ColdRefs{}
	mut body := i64(0)
	for l in 0 .. ccache_levels {
		c, _, _ := ccache_level(dc, l, ccache_n)
		lc << c
		body += c.im.body
	}
	assert body > 4 * 1024 * 1024, 'the levels (${body} bytes) are larger than the cache'
	mut sc := cold_stack_of(lc, names, sums)
	got := ccache_answers(sc, ccache_levels, ccache_n, 11)
	assert cold_mapped_image_bytes() - base == 0, 'a cached image mapped ${cold_mapped_image_bytes() - base} bytes'
	assert cold_cache_bytes() > 0, 'the lookups read through the cache'
	assert cold_cache_bytes() <= 1024 * 1024, 'the cache holds ${cold_cache_bytes()} bytes over its 1 MiB'
	assert got.len == want.len
	for i in 0 .. got.len {
		assert got[i] == want[i], 'answer ${i}: cached `${got[i]}`, mapped `${want[i]}`'
	}
	// a walk still reads the whole level, through a mapping of its own it drops
	h := sfilt_refs_hashes(lc[0])
	assert h.len == lc[0].size()
	assert cold_mapped_image_bytes() - base == 0, 'the walk left its view mapped'
	sc.close()
}

// a cached level's merge reads both levels whole and answers the bytes the
// mapped mode's merge answers
fn test_a_cached_merge_writes_the_mapped_merge_bytes_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(old)
	}
	dm := ccache_dir('mm')
	defer {
		os.rmdir_all(dm) or {}
	}
	a, na, sa := ccache_level(dm, 0, 3_000)
	b, nb, sb := ccache_level(dm, 1, 3_000)
	mut sm := cold_stack_of([a, b], [na, nb], [sa, sb])
	want := cold_merge_join(sm) or { panic(err) }
	wantg := cold_merge_group(sm, 0) or { panic(err) }
	sm.close()
	cold_cache_set_mb(1)
	dc := ccache_dir('mc')
	defer {
		os.rmdir_all(dc) or {}
	}
	base := cold_mapped_image_bytes()
	c, _, _ := ccache_level(dc, 0, 3_000)
	d, _, _ := ccache_level(dc, 1, 3_000)
	mut sc := cold_stack_of([c, d], [na, nb], [sa, sb])
	got := cold_merge_join(sc) or { panic(err) }
	gotg := cold_merge_group(sc, 0) or { panic(err) }
	assert cold_mapped_image_bytes() - base == 0
	assert got == want, 'the cached merge answered other bytes'
	assert gotg == wantg, 'the cached group merge answered other bytes'
	sc.close()
}
