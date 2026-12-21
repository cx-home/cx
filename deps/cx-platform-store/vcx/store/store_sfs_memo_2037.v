@[has_globals]
module store

// P25X (cx-private#2037, pp2037-p25xa): the thread's answers of stored
// sub-tables. A stored sub-table (a held CXSFLT02/03 file at an offset) never
// changes and its file id is never reused, so what a lookup read of it for a
// key hash answers for that key while the table holds it — across adopts of
// new stacks (the table is carried, its stored sub-tables with it). An append
// asks its keys first with no lock held (the first touch, the speculation)
// and again under the store's op-lock (the commit): the second ask reads no
// stored table, it is only checked here. Direct-mapped, sfm_n answers a
// thread (32 B each), and before them a ring of the thread's last sfm_ring
// answers (an append's own asks, W2 ~20 a stored table, never collide out);
// an answer of more than 7 slots is not kept.
const sfm_n = 512
const sfm_ring = 64

struct SfmEnt {
mut:
	fid  u64
	foff i64
	h    u64
	n    u8
	sl   [7]u8
}

@[thread_local]
__global (
	g_sfm    voidptr // the thread's [sfm_n + sfm_ring]SfmEnt, allocated at its first stored read
	g_sfm_ri int     // the ring's next place
)

__global (
	g_sfs_file_ids u64 // the last stored-table file id given (ids start at 1)
	g_sfm_hits     u64 // stored sub-table answers taken from the thread's memo (counted)
)

fn sfs_file_id() u64 {
	return C.atomic_fetch_add_u64(voidptr(&g_sfs_file_ids), 1) + 1
}

@[inline]
fn sfm_at(fid u64, foff i64, h u64) &SfmEnt {
	i := ((h ^ (fid * 0x9e3779b97f4a7c15) ^ u64(foff) * 0xc2b2ae3d27d4eb4f) >> 23) & (sfm_n - 1)
	return unsafe { &SfmEnt(&u8(g_sfm) + int(i) * int(sizeof(SfmEnt))) }
}

// SfmRes — one stored sub-table's answer for a key, on the stack (no heap
// allocation an ask, P25X): at most 16 slots; more is `over` (the caller
// then reads every covered level)
struct SfmRes {
mut:
	n    int
	sl   [16]u8
	over bool
}

@[inline]
fn (mut r SfmRes) add(sl int) {
	for i in 0 .. r.n {
		if r.sl[i] == u8(sl) {
			return
		}
	}
	if r.n < 16 {
		r.sl[r.n] = u8(sl)
		r.n++
	} else {
		r.over = true
	}
}

// sfm_get — the thread's kept answer of sub-table (fid, foff) for `h`, into
// `out`; false when none is kept
fn sfm_get(fid u64, foff i64, h u64, mut out SfmRes) bool {
	if g_sfm == unsafe { nil } {
		return false
	}
	mut e := sfm_at(fid, foff, h)
	if e.fid != fid || e.foff != foff || e.h != h {
		mut hit := false
		for k in 0 .. sfm_ring {
			r := sfm_ring_at((g_sfm_ri + sfm_ring - 1 - k) % sfm_ring)
			if r.fid == fid && r.foff == foff && r.h == h {
				e = r
				hit = true
				break
			}
		}
		if !hit {
			return false
		}
	}
	for i in 0 .. int(e.n) {
		out.add(int(e.sl[i]))
	}
	if g_sfp_count {
		C.atomic_fetch_add_u64(voidptr(&g_sfm_hits), 1)
	}
	return true
}

// sfm_put — keep `got` as sub-table (fid, foff)'s answer for `h`
fn sfm_put(fid u64, foff i64, h u64, got SfmRes) {
	if got.n > 7 || got.over {
		return
	}
	if g_sfm == unsafe { nil } {
		g_sfm = unsafe { C.calloc(sfm_n + sfm_ring, sizeof(SfmEnt)) }
		if g_sfm == unsafe { nil } {
			return
		}
	}
	for k in 0 .. 2 {
		mut e := if k == 0 { sfm_at(fid, foff, h) } else { sfm_ring_at(g_sfm_ri) }
		e.fid = fid
		e.foff = foff
		e.h = h
		e.n = u8(got.n)
		for i in 0 .. got.n {
			e.sl[i] = got.sl[i]
		}
	}
	g_sfm_ri = (g_sfm_ri + 1) % sfm_ring
}

@[inline]
fn sfm_ring_at(i int) &SfmEnt {
	return unsafe { &SfmEnt(&u8(g_sfm) + (sfm_n + i) * int(sizeof(SfmEnt))) }
}
