@[has_globals]
module store

import os
import cxstore
import sync.stdatomic

// store_cold_filter_pin.v — cx-private#2037 LEVERS C1 (switch CX_2037_C1):
// a cached level's filters read without the cache's shard lock.

__global (
	g_cold_c1         u64 // 0 = not read yet, 1 = on, 2 = off
	g_cold_fpin_bytes u64 // the filter bytes pinned by open cached images
)

// cold_c1_on — CX_2037_C1 (default on; =0 the base path), read once.
fn cold_c1_on() bool {
	mut s := stdatomic.load_u64(&g_cold_c1)
	if s == 0 {
		s = if os.getenv('CX_2037_C1') == '0' { u64(2) } else { u64(1) }
		stdatomic.store_u64(&g_cold_c1, s)
	}
	return s == 1
}

// cold_c1_set sets the switch (tests); answers the old setting.
fn cold_c1_set(on bool) bool {
	old := cold_c1_on()
	stdatomic.store_u64(&g_cold_c1, if on { u64(1) } else { u64(2) })
	return old
}

// cold_filter_pinned_bytes — the filter bytes open cached images pin.
fn cold_filter_pinned_bytes() i64 {
	return i64(stdatomic.load_u64(&g_cold_fpin_bytes))
}

const cold_fpin_slots = 4

__global (
	g_cold_fpin_cap  u64 // CX_2037_C1_MB in bytes (0 = not read yet)
	g_cold_fpin_over u64 // filters not pinned: over the budget
)

// cold_fpin_cap — the filter bytes the process pins at most
// (CX_2037_C1_MB, 64 by default); a filter past it reads through the cache.
fn cold_fpin_cap() u64 {
	mut c := stdatomic.load_u64(&g_cold_fpin_cap)
	if c == 0 {
		mb := os.getenv('CX_2037_C1_MB').int()
		c = u64(if mb > 0 { mb } else { 64 }) * 1024 * 1024
		stdatomic.store_u64(&g_cold_fpin_cap, c)
	}
	return c
}

// fpin answers the pinned copy of the filter at `at` (its bit count, then its
// words) — pinning it on its first probe — or an empty view when the filter
// is not pinned: the switch is off, the image does not read through the cache,
// the budget is spent, another thread is filling it, or no slot is free. A
// pinned filter is read with no lock: its bytes never change, and it is freed
// only at the image's close (as its block table is).
fn (im &ColdImage) fpin(at int) []u8 {
	if !im.cached || im.view || !cold_c1_on() || im.nopin {
		return []u8{}
	}
	if g_sfp_count {
		stdatomic.add_u64(&g_fpin_probes, 1)
	}
	key := u64(at)
	for i in 0 .. cold_fpin_slots {
		pa := unsafe { &im.fpin_at[i] }
		mut a := stdatomic.load_u64(pa)
		if a == 0 {
			mut exp := u64(0)
			if C.atomic_compare_exchange_strong_u64(pa, &exp, key) {
				p, n := im.fpin_fill(at)
				stdatomic.store_u64(unsafe { &im.fpin_n[i] }, n)
				stdatomic.store_u64(unsafe { &im.fpin_p[i] }, p)
				if p > 1 {
					return unsafe { cold_bytes_view(&u8(voidptr(p)), int(n)) }
				}
				return []u8{}
			}
			a = exp
		}
		if a == key {
			p := stdatomic.load_u64(unsafe { &im.fpin_p[i] })
			if p > 1 {
				n := stdatomic.load_u64(unsafe { &im.fpin_n[i] })
				return unsafe { cold_bytes_view(&u8(voidptr(p)), int(n)) }
			}
			return []u8{}
		}
	}
	return []u8{}
}

// fpin_fill copies the filter at `at` off the collector's heap: its blocks
// read by pread and checked against their CRCs, not through the cache (a
// pinned filter never takes a cache slot). Answers its address and bytes, or
// 1 when it is not pinned (malformed — the probe then answers as before — or
// over the budget).
fn (im &ColdImage) fpin_fill(at int) (u64, u64) {
	w := u64(im.u64(at))
	m := w & ~cold_filter_blocked
	unit := if w & cold_filter_blocked == 0 { u64(64) } else { u64(512) }
	if m == 0 || m % unit != 0 || u64(at) + 8 + m / 8 > u64(im.body) {
		return 1, 0
	}
	n := 8 + m / 8
	if stdatomic.add_u64(&g_cold_fpin_bytes, int(n)) > cold_fpin_cap() {
		stdatomic.sub_u64(&g_cold_fpin_bytes, int(n))
		stdatomic.add_u64(&g_cold_fpin_over, 1)
		return 1, 0
	}
	buf := unsafe { &u8(C.malloc(usize(n))) }
	im.cread_direct(at, int(n), buf)
	return u64(voidptr(buf)), n
}

// cread_direct copies the image's bytes [off, off+n) into `dst` by pread,
// each block checked against its CRC; the cache is not read or filled.
fn (im &ColdImage) cread_direct(off int, n int, dst &u8) {
	tmp := unsafe { &u8(C.malloc(usize(im.bs))) }
	defer {
		unsafe { C.free(tmp) }
	}
	mut done := 0
	mut b := off / im.bs
	for done < n {
		bs := b * im.bs
		be := if (b + 1) * im.bs < im.body { (b + 1) * im.bs } else { im.body }
		bn := be - bs
		if im.cpread(tmp, bn, i64(bs)) != bn {
			panic('cx store: checkpoint image ${im.path}: block ${b} does not read — restore the store')
		}
		stdatomic.add_u64(&g_cold_preads, 1)
		if cxstore.crc32_ieee(unsafe { cold_bytes_view(tmp, bn) }) != u32(cold_u32_at(im.tabd,
			4 * b)) {
			panic('cx store: checkpoint image ${im.path} is corrupt (block ${b} fails its CRC-32) — restore the store')
		}
		lo := off + done - bs
		cn := if bn - lo < n - done { bn - lo } else { n - done }
		unsafe { vmemcpy(dst + done, tmp + lo, cn) }
		done += cn
		b++
	}
}

// fpin_release frees the image's pinned filters (at its close).
fn (mut im ColdImage) fpin_release() {
	for i in 0 .. cold_fpin_slots {
		p := im.fpin_p[i]
		if p > 1 {
			unsafe { C.free(voidptr(p)) }
			stdatomic.sub_u64(&g_cold_fpin_bytes, int(im.fpin_n[i]))
		}
		im.fpin_p[i] = 0
		im.fpin_n[i] = 0
		im.fpin_at[i] = 0
	}
}

// cold_filter_has_pinned probes a pinned filter `d` (cold_filter_has's
// answer, both forms): no lock, no copy.
fn cold_filter_has_pinned(d []u8, h u64) bool {
	w := u64(cold_u64(d, 0))
	if w & cold_filter_blocked == 0 {
		m := w
		dd := (h >> 32) | (h << 32) | 1
		mut x := h
		for _ in 0 .. cold_filter_probes {
			bit := x % m
			if u64(cold_u64(d, 8 + 8 * int(bit >> 6))) & (u64(1) << (bit & 63)) == 0 {
				return false
			}
			x += dd
		}
		return true
	}
	m := w & ~cold_filter_blocked
	base := 8 + 64 * int(((h >> 32) * (m / 512)) >> 32)
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		if u64(cold_u64(d, base + 8 * int(bit >> 6))) & (u64(1) << (bit & 63)) == 0 {
			return false
		}
	}
	return true
}

// fpin_ptr — fpin's pinned copy as its address (0 / 1: not pinned), with no
// slice view made (P8X (1): the view was a heap allocation a probe)
fn (im &ColdImage) fpin_ptr(at int) u64 {
	if !im.cached || im.view || !cold_c1_on() || im.nopin {
		return 0
	}
	if g_sfp_count {
		stdatomic.add_u64(&g_fpin_probes, 1)
	}
	key := u64(at)
	for i in 0 .. cold_fpin_slots {
		pa := unsafe { &im.fpin_at[i] }
		mut a := stdatomic.load_u64(pa)
		if a == 0 {
			mut exp := u64(0)
			if C.atomic_compare_exchange_strong_u64(pa, &exp, key) {
				p, n := im.fpin_fill(at)
				stdatomic.store_u64(unsafe { &im.fpin_n[i] }, n)
				stdatomic.store_u64(unsafe { &im.fpin_p[i] }, p)
				return p
			}
			a = exp
		}
		if a == key {
			return stdatomic.load_u64(unsafe { &im.fpin_p[i] })
		}
	}
	return 0
}

// cold_filter_has_pinned_p — cold_filter_has_pinned over the pinned copy at
// `p` (8-byte aligned: malloc'd, its words at 8 + 8k), the words loaded in
// place (the images are little-endian, as the hosts)
fn cold_filter_has_pinned_p(p u64, h u64) bool {
	wp := unsafe { &u64(voidptr(p)) }
	w := unsafe { wp[0] }
	if w & cold_filter_blocked == 0 {
		m := w
		dd := (h >> 32) | (h << 32) | 1
		mut x := h
		for _ in 0 .. cold_filter_probes {
			bit := x % m
			if unsafe { wp[1 + int(bit >> 6)] } & (u64(1) << (bit & 63)) == 0 {
				return false
			}
			x += dd
		}
		return true
	}
	m := w & ~cold_filter_blocked
	base := 1 + 8 * int(((h >> 32) * (m / 512)) >> 32)
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		if unsafe { wp[base + int(bit >> 6)] } & (u64(1) << (bit & 63)) == 0 {
			return false
		}
	}
	return true
}
