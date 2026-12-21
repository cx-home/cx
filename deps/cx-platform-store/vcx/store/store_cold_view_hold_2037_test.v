module store

import os

// cx-private#2037 P19X (CX_2037_MHOLD): every scan view of a cached level —
// a merge's, a filter build's, a whole-level walk's — malloc'd a private
// 2 MiB block buffer and walk_end freed it: ~139 a second under W2 (2,788 in
// 20 s, ~292 MB/s of malloc churn; site store__ColdImage_cached_view + 176 in
// pp2037-p12xb2's census), the malloc zone's fragmentation growing through
// the run. With the switch on, walk_end gives the buffer back to a pool the
// next view takes it from: views malloc a buffer only past the most that were
// open at once, and read the same records.

const cvh_n = 1 << 14

fn cvh_level(dir string, name string) &ColdRefs {
	return cvh_level_n(dir, name, cvh_n)
}

fn cvh_level_n(dir string, name string, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	pad := 'q'.repeat(40)
	for k in 0 .. n {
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

fn cvh_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_cvh_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// a walk through the view: every 97th record found, one absent
fn cvh_walk(v &ColdRefs) {
	pad := 'q'.repeat(40)
	for k := 0; k < cvh_n; k += 97 {
		assert v.doc_find('ref/${pad}/${k:08}') >= 0
	}
	assert v.doc_find('ref/${pad}/${cvh_n:08}') < 0
}

fn test_mhold_on_views_reuse_held_buffers_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := cvh_dir('on')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut a := cvh_level(dir, 'cvh-a')
	mut b := cvh_level(dir, 'cvh-b')
	mut c := cvh_level(dir, 'cvh-c')
	defer {
		a.close()
		b.close()
		c.close()
	}
	assert a.im.cached, 'the level reads through the cache'
	cold_mhold_set(true)
	defer {
		cold_mhold_set(false)
	}
	m0 := cold_view_mallocs()
	// one view at a time, forty times
	for _ in 0 .. 40 {
		v := a.walk_view()
		assert voidptr(v) != voidptr(a) && v.im.view
		cvh_walk(v)
		v.walk_end(a)
	}
	one := cold_view_mallocs() - m0
	// three open at once (a merge's levels), ten times
	m1 := cold_view_mallocs()
	for _ in 0 .. 10 {
		va := a.walk_view()
		vb := b.walk_view()
		vc := c.walk_view()
		cvh_walk(va)
		cvh_walk(vb)
		cvh_walk(vc)
		vc.walk_end(c)
		va.walk_end(a)
		vb.walk_end(b)
	}
	three := cold_view_mallocs() - m1
	eprintln('cvh on: 40 single views malloc ${one} buffers; 10 x 3 nested views malloc ${three}')
	// red: 40 and 30 (one a view)
	assert one <= 1, '${one} view buffers malloc\'d over 40 views one at a time'
	assert three <= 2, '${three} view buffers malloc\'d over 10 rounds of 3 nested views (1 already held)'
}

// the switch off is today's view: one buffer malloc'd a view
fn test_mhold_off_one_buffer_a_view_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := cvh_dir('off')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut a := cvh_level(dir, 'cvh-off')
	defer {
		a.close()
	}
	cold_mhold_set(false)
	m0 := cold_view_mallocs()
	for _ in 0 .. 12 {
		v := a.walk_view()
		cvh_walk(v)
		v.walk_end(a)
	}
	assert cold_view_mallocs() - m0 == 12
}

// W2's merges open a view on every level of the stack at once (ColdStack.
// scan_view), most of them levels far smaller than 2 MiB (the levels the refs
// checkpoints cap): with the switch on a view's buffer is the image's body
// rounded up to its blocks when that is under 2 MiB — the held pool keeps
// the full-size ones (pp2037-p19xa's census on arm m19: with the pool alone
// still ~123 2 MiB view mallocs a second, store__ColdImage_cached_view + 192)
fn test_mhold_on_a_small_level_views_through_a_buffer_of_its_size_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := cvh_dir('small')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s := cvh_level_n(dir, 'cvh-small', 300)
	defer {
		s.close()
	}
	assert s.im.cached
	cold_mhold_set(true)
	defer {
		cold_mhold_set(false)
	}
	body := s.im.body
	bs := s.im.bs
	want := ((body + bs - 1) / bs) * bs
	assert want < cold_view_bytes, 'the level is under 2 MiB (${body} B)'
	b0 := cold_view_mbytes()
	m0 := cold_view_mallocs()
	pad := 'q'.repeat(40)
	mut vbytes := 0
	for _ in 0 .. 5 {
		v := s.walk_view()
		vbytes = v.im.vn * v.im.bs
		for k in 0 .. 300 {
			assert v.doc_find('ref/${pad}/${k:08}') >= 0
		}
		assert v.doc_find('ref/${pad}/${300:08}') < 0
		v.walk_end(s)
	}
	n := cold_view_mallocs() - m0
	bytes := cold_view_mbytes() - b0
	eprintln('cvh small: body ${body} B (bs ${bs}): view buffer ${vbytes} B; 5 views malloc ${n} buffers, ${bytes} B')
	// its blocks exactly (design-private2037q 19:11: min(2 MiB, the image's
	// bytes rounded to blocks)), held and reused: one malloc at most
	assert vbytes <= want, 'a ${body} B level is viewed through a ${vbytes} B buffer (bound ${want})'
	assert n <= 1, '${n} view buffers malloc\'d for 5 views of a ${body} B level'
}

// design-private2037q 19:11: a view allocates its buffer at its first read —
// a join that reads few of the levels it views allocates few
fn test_mhold_on_a_view_allocates_at_its_first_read_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(32)
	defer {
		cold_cache_set_mb(old)
	}
	dir := cvh_dir('lazy')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut a := cvh_level(dir, 'cvh-lazy')
	defer {
		a.close()
	}
	cold_mhold_set(true)
	defer {
		cold_mhold_set(false)
	}
	m0 := cold_view_mallocs()
	v := a.walk_view()
	unread := v.im.vbuf == unsafe { nil }
	v.walk_end(a)
	w := a.walk_view()
	cvh_walk(w)
	read := w.im.vbuf != unsafe { nil }
	w.walk_end(a)
	eprintln('cvh lazy: an unread view holds a buffer: ${!unread}; a read one: ${read}; mallocs ${cold_view_mallocs() - m0}')
	// red: the buffer is taken when the view is made
	assert unread, 'a view that reads nothing holds a buffer'
	assert read
}

// design-private2037q 19:11: what the pool holds between walks is capped in
// bytes (<= 8 MiB), not in buffers
fn test_mhold_on_the_held_bytes_are_capped_at_8_mib_2037() {
	$if windows {
		return
	}
	old := cold_cache_set_mb(64)
	defer {
		cold_cache_set_mb(old)
	}
	dir := cvh_dir('cap')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut ls := []&ColdRefs{}
	for i in 0 .. 6 {
		ls << cvh_level(dir, 'cvh-cap-${i}')
	}
	defer {
		for mut l in ls {
			l.close()
		}
	}
	cold_mhold_set(true)
	defer {
		cold_mhold_set(false)
	}
	// six 2 MiB views live at once (a merge's), all read, then all ended
	mut vs := []&ColdRefs{}
	for l in ls {
		v := l.walk_view()
		cvh_walk(v)
		vs << v
	}
	for i, v in vs {
		v.walk_end(ls[i])
	}
	held := cold_view_held_bytes()
	eprintln('cvh cap: 6 x ${ls[0].im.body} B levels viewed at once; held after: ${held} B')
	// red: 12 MiB (the 64 MiB class pool keeps all six)
	assert held <= 8 * 1024 * 1024, '${held} B of view buffers held between walks'
}
