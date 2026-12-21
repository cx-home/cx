module code

// native_arena_pages_test.v — a call's pages go back (cx-private#1934, lever
// 9; performance_budget.md §6 "A call's pages go back, and one leaf"): an
// arena's standard chunks are mapped from the system and unmapped at
// free_all, so a dropped phase's memory leaves the process — a freed 64 KB
// malloc block stayed resident in its zone, and binary-trees 16's stretch
// tree (6 MB, dropped before the depth lines) stayed under the lines' peak.
// A big chunk (over the standard size) is mapped the same way, its mapped
// size in a 16-byte header, and unmapped at its free — six freed 1 MB malloc
// blocks stayed resident too (macOS's large cache). The resident set is read
// by native_resident_bytes.

const nap_chunks = 96 // 96 x 64 KB = 6 MB, binary-trees 16's stretch tree
const nap_mb = i64(1024 * 1024)

fn nap_arena() NArena {
	return NArena{
		chunks: unsafe { native_no_u64s }
		spare:  unsafe { native_no_ptrs }
	}
}

// nap_touch takes n allocations of sz bytes and writes every byte of them
fn nap_touch(mut a NArena, n int, sz i64) {
	for _ in 0 .. n {
		p := native_arena_alloc(&a, sz)
		assert !isnil(p), 'arena allocation of ${sz} bytes'
		unsafe { C.memset(p, 1, usize(sz)) }
	}
}

fn test_a_calls_standard_chunks_go_back_to_the_system() {
	r0 := native_resident_bytes()
	if r0 == 0 {
		println('skip: no resident size on this system')
		return
	}
	mut a := nap_arena()
	nap_touch(mut a, nap_chunks, native_chunk - 16)
	assert a.nchunks() == nap_chunks, '${a.nchunks()} chunks for ${nap_chunks} allocations'
	assert a.total == i64(nap_chunks) * native_chunk
	r1 := native_resident_bytes()
	assert r1 - r0 >= 5 * nap_mb, 'the arena touched 6 MB: resident ${r0} -> ${r1}'
	a.free_all()
	r2 := native_resident_bytes()
	assert r2 - r0 <= nap_mb, 'free_all gave the pages back (two chunks kept by the thread): resident ${r0} -> ${r1} -> ${r2}'
	assert a.nchunks() == 0 && a.total == 0
	// the next arena takes the thread's two kept chunks first, then the
	// system's; free_all counts the same either way
	mut b := nap_arena()
	nap_touch(mut b, 4, native_chunk - 16)
	assert b.nchunks() == 4 && b.total == 4 * native_chunk
	b.free_all()
	r3 := native_resident_bytes()
	assert r3 - r0 <= nap_mb, 'the second arena gave its pages back: resident ${r0} -> ${r3}'
}

fn test_a_calls_big_chunks_go_back_at_their_free() {
	// a big chunk's bump starts after its header and stays 16-byte aligned
	mut h := nap_arena()
	q := native_arena_alloc(&h, nap_mb)
	assert !isnil(q) && u64(q) % 16 == 0
	assert h.nchunks() == 1 && h.total == nap_mb && h.left == 0
	h.free_all()
	r0 := native_resident_bytes()
	if r0 == 0 {
		println('skip: no resident size on this system')
		return
	}
	mut a := nap_arena()
	nap_touch(mut a, 6, nap_mb)
	assert a.nchunks() == 6, '${a.nchunks()} chunks for six 1 MB allocations'
	assert a.total == 6 * nap_mb
	r1 := native_resident_bytes()
	assert r1 - r0 >= 5 * nap_mb, 'the arena touched 6 MB: resident ${r0} -> ${r1}'
	a.free_all()
	r2 := native_resident_bytes()
	assert r2 - r0 <= nap_mb, 'free_all gave the big chunks back: resident ${r0} -> ${r1} -> ${r2}'
}
