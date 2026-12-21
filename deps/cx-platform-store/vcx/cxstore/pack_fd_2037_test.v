module cxstore

import os

// cx-private#2037 LEVERS P10X (S-D + M-E; switch CX_2037_PACKFD, read at the
// backend's open, on unless set to 0). On the 10 M W2 store a writer's first
// touch of a stream reads its head object off the lock (warm_pack_object),
// and the base OPENS the pack file for every such read: __open 2,378 + pread
// 7,103 samples of 9,481 (3.0 % of append wall). The held packs are MAPPED,
// and the pages lookups touch stay resident as file pages (38-65 MB).
// Green: the held packs' descriptors stay open in a bounded table (closed
// with the pack at a seal / fold), the warm read uses them, and every read of
// a held pack is a pread — no pack mapping is live.
// Red: opens per first-touch read after warm-up == 0 (1 on the base) and
// live mapped pack bytes == 0 (> 0 on the base). Counters, not timings.

fn packfd_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_packfd_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn packfd_payload(s int, i int) []u8 {
	mut p := 'packfd-seg-${s}-obj-${i}-'.bytes()
	p << []u8{len: 60 + (i % 90), init: u8(`a` + u8(i % 26))}
	return p
}

// packfd_store writes 6 segments of 3,000 objects (no fold) and answers the
// backend holding them open
fn packfd_store(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	for s in 0 .. 6 {
		for i in 0 .. 3000 {
			b.put_object(packfd_payload(s, i)) or { panic(err) }
		}
		b.flush_segment() or { panic(err) }
	}
	return b
}

// packfd_touch reads `n` objects the way a writer's first touch reads them
// (held_guesses under the lock, warm_pack_object off it) and answers how many
// came back whole
fn packfd_touch(b &PackObjectBackend, from int, n int) int {
	mut got := 0
	for k in from .. from + n {
		s := k % 6
		i := (k * 7) % 3000
		want := packfd_payload(s, i)
		key := object_name(want)
		for g in b.held_guesses(key) {
			if o := warm_pack_object(g, key) {
				assert o == want
				got++
				break
			}
		}
	}
	return got
}

fn test_packfd_first_touch_opens_nothing_and_no_pack_is_mapped() {
	$if !(linux || macos) {
		return
	}
	os.unsetenv('CX_2037_PACKFD')
	_, mapped0 := pack_fd_counts()
	live0 := pack_fd_live()
	dir := packfd_dir('on')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := packfd_store(dir)
	assert b.pack_count() == 6
	// one descriptor a held pack, kept open
	assert pack_fd_live() - live0 == 6
	// warm-up: the first reads of each pack
	assert packfd_touch(b, 0, 60) >= 58
	pack_fd_counts_reset()
	n := 600
	got := packfd_touch(b, 1000, n)
	assert got * 100 >= n * 98, 'warm reads answered ${got} of ${n}'
	opens, mapped := pack_fd_counts()
	assert opens == 0, 'opens per first-touch read after warm-up: ${opens} for ${n} reads'
	assert mapped - mapped0 == 0, 'mapped pack bytes live with 6 packs held: ${mapped - mapped0}'
	// every read of a held pack answers as before
	for k in 0 .. 200 {
		want := packfd_payload(k % 6, k * 13 % 3000)
		key := object_name(want)
		assert b.packs_have(key)
		p := b.packs_get(key) or {
			assert false, 'packs_get lost object ${k}'
			return
		}
		assert p == want
	}
	assert !b.packs_have(object_name('not in any pack'.bytes()))
	mut all := 0
	for r in b.packs {
		all += r.rd.hashes().len
	}
	assert all == 6 * 3000
	// a fold reads its two sources by pread too, closes their descriptors
	// and holds the merged pack's
	maps0 := pack_fd_maps()
	b.fold_drain() or { panic(err) }
	assert pack_fd_maps() == maps0, 'the fold mapped ${pack_fd_maps() - maps0} packs'
	assert b.pack_count() < 6
	assert pack_fd_live() - live0 == b.pack_count(), 'descriptors ${pack_fd_live() - live0} for ${b.pack_count()} held packs after the fold'
	pack_fd_counts_reset()
	assert packfd_touch(b, 2000, 100) >= 98
	opens2, _ := pack_fd_counts()
	assert opens2 == 0
	b.release()
	assert pack_fd_live() == live0, 'the released packs left ${pack_fd_live() - live0} descriptors open'
	_, mapped2 := pack_fd_counts()
	assert mapped2 - mapped0 == 0
	mut r := open_pack_object_backend(dir)
	objs := r.load_objects() or { panic(err) }
	assert objs.len == 6 * 3000
	r.release()
}

fn test_packfd_off_restores_the_mapped_packs_and_an_open_per_read() {
	$if !(linux || macos) {
		return
	}
	os.setenv('CX_2037_PACKFD', '0', true)
	defer {
		os.unsetenv('CX_2037_PACKFD')
	}
	_, mapped0 := pack_fd_counts()
	dir := packfd_dir('off')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := packfd_store(dir)
	assert packfd_touch(b, 0, 60) >= 58
	pack_fd_counts_reset()
	got := packfd_touch(b, 1000, 300)
	opens, mapped := pack_fd_counts()
	assert opens >= u64(got) && got >= 294, 'off: ${opens} opens for ${got} reads'
	assert mapped - mapped0 > 0
	maps0 := pack_fd_maps()
	b.fold_drain() or { panic(err) }
	assert pack_fd_maps() > maps0
	assert packfd_touch(b, 2000, 60) >= 58
	b.release()
	_, mapped2 := pack_fd_counts()
	assert mapped2 - mapped0 == 0
}
