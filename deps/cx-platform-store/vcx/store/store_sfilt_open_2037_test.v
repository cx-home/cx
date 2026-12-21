module store

import cxstore
import os
import sync.stdatomic

// cx-private#2037 P4X (M-B): the open of a 10,000,000-aggregate store peaked
// at 437 MB of footprint — collector live 67 -> 176 -> 282 MB on one thread,
// 10-30 MB after — under sfilt_open_at > sfilt_refs_hashes: the rebuild kept
// every capped level's key hashes in one list (8 B a key) before it created
// the filter, and an open that found an image read it whole onto the
// collector's heap, then hashed every capped level the image did not name
// from its records (a background write lands only when the levels capped
// since the last one pass a quarter of those it covers).
// The open reads, over >= 100 capped levels x 10,000 keys:
//   (a) the most bytes of key hashes held at once <= 64 KiB (the rebuild
//       streams level by level into a filter sized from the level counts),
//       and no image bytes on the collector's heap;
//   (b) after checkpoints (no clean close) no key hashed from a level's
//       records: the image and the per-level key files of the levels capped
//       since it cover every capped level.
// cx-private#2037 L1-B: these are the Bloom open's counters (sfopen, the
// CXSFLT01 image), the store's open only with the precise table off —
// sfilt_adopt_at takes it under !sfp_switch(); with CX_2037_SFPREC=1 (+
// SFSMALL) the open is sfs_open's and no sfopen counter moves. So the three
// tests pin that switch set (sfo_pin); the twins at the end assert (a) and
// (b) of the stored precise table under the landing switches.

const sfo_levels = 100
const sfo_keys = 10_000
const sfo_cap = 20_000 // 2 * (10,000 docs + 3,334 aliases) >= cap: every level capped

fn sfo_key(k int) string {
	if k % 7 == 0 {
		return 'ref/${k}'
	}
	// '${x:016x}', zero-padded by hand: the width path measures every formatted
	// string's graphemes, and this key is built millions of times a run
	// (cx-platform-store#178 slice 2: 85 % of the rebuild test's thread in sfo_key)
	h := (u64(k) * 0x9e3779b97f4a7c15).hex()
	return 'sha2-256:' + ('0'.repeat(16 - h.len) + h).repeat(4)
}

fn sfo_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  sfo_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sfo_key(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, '.cxpack-refs-${seed:08}') or { panic(err) }
}

struct SfoLevels {
	levels []&ColdRefs
	names  []string
	sums   []string
}

fn sfo_build() SfoLevels {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for sd in 0 .. sfo_levels {
		levels << sfo_level(sd, sfo_keys)
		names << '.cxpack-refs-${sd:08}'
		sums << '${sd}'
	}
	return SfoLevels{levels, names, sums}
}

// the store's root: each level's file beside the filter images (an image
// write removes the key files of levels whose file is gone)
fn sfo_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_sfo_2037_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	for sd in 0 .. sfo_levels {
		os.write_file(os.join_path(root, '.cxpack-refs-${sd:08}'), '') or { panic(err) }
	}
	return root
}

fn sfo_every_key_held(f &StackFilter) {
	for sd in 0 .. sfo_levels {
		for i in 0 .. sfo_keys {
			k := sfo_key(sd * 1_000_000 + i)
			assert sfilt_has(f, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} })), 'level ${sd}: ${k}'
			if i % 3 == 0 {
				assert sfilt_has(f, cold_name_hash('a/${sd * 1_000_000 + i}')), 'level ${sd}: alias a/${sd * 1_000_000 + i}'
			}
		}
	}
}

// (a) no image beside the levels: the open rebuilds, holding no list of
// every level's hashes
fn test_the_open_rebuild_streams_the_levels_into_the_filter_2037() {
	envp := sfo_pin('0', '0')
	defer {
		sfo_pin(envp[0], envp[1])
	}
	lv := sfo_build()
	root := sfo_root('a')
	defer {
		os.rmdir_all(root) or {}
	}
	st := cold_stack_of(lv.levels, lv.names, lv.sums)
	sfopen_stats_reset()
	sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, unsafe { nil }, st)
	sfilt_bg_wait()
	s := *sfopen_st()
	eprintln('rebuild open: ${sfopen_stats_line()}')
	assert s.rebuilds == 1, sfopen_stats_line()
	assert st.sfilt_covered() == sfo_levels
	assert s.held_max <= 64 * 1024, 'the open held ${s.held_max} bytes of key hashes at once (8 B a key of every capped level): ${sfopen_stats_line()}'
	sfo_every_key_held(st.sfilt)
}

// (b) a store that only checkpointed (no clean close): one capped level a
// checkpoint, 100 of them; the next open reads the image and the levels'
// key files, and walks no level's records
fn test_the_open_after_checkpoints_reads_no_level_records_2037() {
	envp := sfo_pin('0', '0')
	defer {
		sfo_pin(envp[0], envp[1])
	}
	lv := sfo_build()
	root := sfo_root('b')
	defer {
		os.rmdir_all(root) or {}
	}
	mut prev := &ColdStack(unsafe { nil })
	for k in 1 .. sfo_levels + 1 {
		st := cold_stack_of(lv.levels[..k], lv.names[..k], lv.sums[..k])
		sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, prev, st)
		prev = st
	}
	sfilt_bg_wait()
	// the process ends without a close; the next one opens the same levels
	re := cold_stack_of(lv.levels, lv.names, lv.sums)
	sfopen_stats_reset()
	sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, unsafe { nil }, re)
	sfilt_bg_wait()
	s := *sfopen_st()
	eprintln('reopen after checkpoints: ${sfopen_stats_line()}')
	assert s.images == 1 && s.rebuilds == 0, sfopen_stats_line()
	assert re.sfilt_covered() == sfo_levels
	assert s.walked == 0, 'the open hashed ${s.walked} keys from the records of the levels capped since the last image: ${sfopen_stats_line()}'
	assert s.heap_img == 0, 'the open read ${s.heap_img} image bytes onto the collector heap: ${sfopen_stats_line()}'
	assert s.held_max <= 64 * 1024, sfopen_stats_line()
	sfo_every_key_held(re.sfilt)
}

// CX_2037_SFOPEN=0: the base open, exactly (the rebuild holds every level's
// hashes at once, an image past its capacity is dropped for a rebuild)
fn test_the_switch_off_opens_as_before_2037() {
	envp := sfo_pin('0', '0')
	defer {
		sfo_pin(envp[0], envp[1])
	}
	mut ss := sfopen_st()
	ss.on = false
	defer {
		ss.on = true
	}
	lv := sfo_build()
	root := sfo_root('c')
	defer {
		os.rmdir_all(root) or {}
	}
	st := cold_stack_of(lv.levels, lv.names, lv.sums)
	sfopen_stats_reset()
	sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, unsafe { nil }, st)
	sfilt_bg_wait()
	s := *sfopen_st()
	eprintln('switch off: ${sfopen_stats_line()}')
	assert !s.on
	assert s.rebuilds == 1 && s.held_max == u64(sfo_levels) * u64(sfo_keys + (sfo_keys + 2) / 3) * 8, sfopen_stats_line()
	keys := os.ls(root) or { []string{} }
	assert !keys.any(it.starts_with(cxpack_sfilt_prefix + sfilt_keys_tag)), 'no key file with the switch off: ${keys}'
}

// sfo_pin sets CX_2037_SFPREC / CX_2037_SFSMALL and answers the values they
// had (both are read at each use)
fn sfo_pin(prec string, small string) []string {
	prev := [os.getenv('CX_2037_SFPREC'), os.getenv('CX_2037_SFSMALL')]
	os.setenv('CX_2037_SFPREC', prec, true)
	os.setenv('CX_2037_SFSMALL', small, true)
	return prev
}

// every 97th doc key and alias of every level answers as the stack without
// its filter
fn sfo_answers_as_without(mut st ColdStack, tag string) {
	for sd in 0 .. sfo_levels {
		for i := sd % 97; i < sfo_keys; i += 97 {
			k := sfo_key(sd * 1_000_000 + i)
			st.sfilt_off = true
			lv0, rec0 := st.doc_lookup(k, st.levels.len)
			st.sfilt_off = false
			lv1, rec1 := st.doc_lookup(k, st.levels.len)
			assert lv1 == sd && [lv1, rec1] == [lv0, rec0], '${tag}: level ${sd}: ${k}'
			n := 'a/${sd * 1_000_000 + i - i % 3}'
			st.sfilt_off = true
			al0, ar0 := st.alias_lookup(n, st.levels.len)
			st.sfilt_off = false
			al1, ar1 := st.alias_lookup(n, st.levels.len)
			assert al1 == sd && [al1, ar1] == [al0, ar0], '${tag}: level ${sd}: ${n}'
		}
	}
}

fn sfo_scans() u64 {
	return stdatomic.load_u64(&g_sfp_key_scans)
}

// (a) under the landing switches (CX_2037_SFPREC=1 CX_2037_SFSMALL=1): no
// stored table beside the levels — the open walks each capped level's keys
// once (no list of every level's hashes: the precise table takes them level
// by level) and answers as the stack without a filter
fn test_the_open_rebuild_walks_each_level_once_sfsmall_2037() {
	envp := sfo_pin('1', '1')
	defer {
		sfo_pin(envp[0], envp[1])
	}
	lv := sfo_build()
	root := sfo_root('as')
	defer {
		os.rmdir_all(root) or {}
	}
	mut st := cold_stack_of(lv.levels, lv.names, lv.sums)
	mut want := u64(0)
	for l in lv.levels {
		want += u64(l.size())
	}
	k0 := sfo_scans()
	sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, unsafe { nil }, st)
	sfilt_bg_wait()
	scans := sfo_scans() - k0
	eprintln('sfsmall rebuild open: keys hashed ${scans} (levels hold ${want}) ${sfs_stats_line()}')
	assert st.sfilt != unsafe { nil } && st.sfilt.pt != unsafe { nil } && st.sfilt.rebuilt
	assert st.sfilt_covered() == sfo_levels
	assert scans == want, 'the open hashed ${scans} keys, the levels hold ${want}'
	sfo_answers_as_without(mut st, 'rebuild')
}

// (b) under the landing switches: a store that only checkpointed (no clean
// close), one capped level a checkpoint; the next open takes the stored
// table and the key files of the levels capped since it, and hashes no
// level's records
fn test_the_open_after_checkpoints_hashes_no_level_records_sfsmall_2037() {
	envp := sfo_pin('1', '1')
	defer {
		sfo_pin(envp[0], envp[1])
	}
	lv := sfo_build()
	root := sfo_root('bs')
	defer {
		os.rmdir_all(root) or {}
	}
	mut prevst := &ColdStack(unsafe { nil })
	for k in 1 .. sfo_levels + 1 {
		st := cold_stack_of(lv.levels[..k], lv.names[..k], lv.sums[..k])
		sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, prevst, st)
		prevst = st
	}
	sfilt_bg_wait()
	// the process ends without a close; the next one opens the same levels
	mut re := cold_stack_of(lv.levels, lv.names, lv.sums)
	k0 := sfo_scans()
	r0 := stdatomic.load_u64(&g_sfs_rejects)
	sfilt_adopt_at(root, cxpack_sfilt_prefix, sfo_cap, unsafe { nil }, re)
	sfilt_bg_wait()
	scans := sfo_scans() - k0
	rejects := stdatomic.load_u64(&g_sfs_rejects) - r0
	eprintln('sfsmall reopen after checkpoints: keys hashed ${scans} rejects ${rejects} ${sfs_stats_line()}')
	assert re.sfilt != unsafe { nil } && re.sfilt.pt != unsafe { nil }
	assert !re.sfilt.rebuilt && rejects == 0, 'the stored table is taken (${g_sfs_reject_why})'
	assert re.sfilt.pt.stored > 0, 'the table is the stored image, read by pread'
	assert re.sfilt_covered() == sfo_levels
	assert scans == 0, 'the open hashed ${scans} keys from the records of the levels capped since the stored table'
	sfo_answers_as_without(mut re, 'reopen')
}
