@[has_globals]
module store

import os
import sync.stdatomic

// cx-private#2037 P8X (1) (pp2037-p8xa; on with CX_2037_SFOFF=1 or
// CX_2037_SFPREC=1, else the walk is as before): a level's removal lists
// have no filter (its doc / alias filters hold its records alone), so a walk
// through a level that removes anything searched the removal list for every
// key, through the block cache, with the key's digest parsed again — on the
// 10 M kit, the SFOFF absent lookup's 137 levels cost 1.45 us each. Each
// level builds, on its first such question, a small blocked Bloom filter over
// its removed doc keys and one over its removed alias names (10 bits a key,
// 7 probes in a 512-bit block, off the collector's heap, freed at the level's
// close); a key it rules out is answered 'not removed here' with no search.
__global (
	g_cold_ddf     u64 // 0 = not read, 1 = on, 2 = off
	g_cold_ddf_mem u64 // the removal filters' bytes
	g_cold_dead_searches u64 // removal-list searches a walk ran (counted with g_sfp_count)
)

@[inline]
fn cold_dead_search_count() {
	if g_sfp_count {
		stdatomic.add_u64(&g_cold_dead_searches, 1)
	}
}

fn cold_ddf_on() bool {
	mut s := stdatomic.load_u64(&g_cold_ddf)
	if s == 0 {
		s = if os.getenv('CX_2037_SFOFF') == '1' || os.getenv('CX_2037_SFPREC') != '0' {
			u64(1)
		} else {
			u64(2)
		}
		stdatomic.store_u64(&g_cold_ddf, s)
	}
	return s == 1
}

// cold_ddf_reset — tests: read the switches again
fn cold_ddf_reset() {
	stdatomic.store_u64(&g_cold_ddf, 0)
}

// cold_ddf_new — a filter over `hs`: [blocks u64][words], malloc'd
fn cold_ddf_new(hs []u64) u64 {
	nb := u64((hs.len * cold_filter_bits_per_key + 511) / 512)
	n := usize(8 + nb * 64)
	p := unsafe { &u64(C.calloc(1, n)) }
	if isnil(p) {
		return 0
	}
	unsafe {
		p[0] = nb
	}
	for h in hs {
		base := 1 + int(((h >> 32) * nb) >> 32) * 8
		g := h * cold_filter_mix
		for i in 0 .. cold_filter_probes {
			bit := (g >> (9 * u64(i))) & 511
			unsafe {
				p[base + int(bit >> 6)] |= u64(1) << (bit & 63)
			}
		}
	}
	stdatomic.add_u64(&g_cold_ddf_mem, int(n))
	return u64(voidptr(p))
}

@[inline]
fn cold_ddf_has(f u64, h u64) bool {
	p := unsafe { &u64(voidptr(f)) }
	nb := unsafe { p[0] }
	base := 1 + int(((h >> 32) * nb) >> 32) * 8
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		if unsafe { p[base + int(bit >> 6)] } & (u64(1) << (bit & 63)) == 0 {
			return false
		}
	}
	return true
}

fn cold_ddf_free(f u64, n int) {
	if f > 1 {
		nb := unsafe { (&u64(voidptr(f)))[0] }
		stdatomic.sub_u64(&g_cold_ddf_mem, int(8 + nb * 64))
		unsafe { C.free(voidptr(f)) }
	}
}

// dead_docs_filter — the level's removed-doc filter (built by the first
// question that claims it; 0 meanwhile and when off or empty)
fn (c &ColdRefs) dead_docs_filter() u64 {
	f := stdatomic.load_u64(&c.ddf)
	if f != 0 || c.ndd == 0 {
		return f
	}
	if !cold_claim_first(&c.ddclaim) {
		return 0
	}
	mut hs := []u64{cap: c.ndd}
	for i in 0 .. c.ndd {
		hs << c.k16_hash(int(c.im.u64(c.ddi + 8 * i)))
	}
	nf := cold_ddf_new(hs)
	stdatomic.store_u64(&c.ddf, nf)
	return nf
}

fn (c &ColdRefs) dead_alias_filter() u64 {
	f := stdatomic.load_u64(&c.adf)
	if f != 0 || c.nda == 0 {
		return f
	}
	if !cold_claim_first(&c.adclaim) {
		return 0
	}
	mut hs := []u64{cap: c.nda}
	for i in 0 .. c.nda {
		hs << c.im.name_hash_at(int(c.im.u64(c.dai + 8 * i)))
	}
	nf := cold_ddf_new(hs)
	stdatomic.store_u64(&c.adf, nf)
	return nf
}

// doc_dead_h — doc_dead for `key` (digest kd, filter hash h): the removal
// filter answers first when the switch is on
fn (c &ColdRefs) doc_dead_h(key string, kd []u8, h u64) bool {
	if c.raw != unsafe { nil } {
		return key in c.raw.ddead
	}
	if c.ndd == 0 {
		return false
	}
	if cold_ddf_on() {
		f := c.dead_docs_filter()
		if f > 1 && !cold_ddf_has(f, h) {
			return false
		}
	}
	cold_dead_search_count()
	return c.doc_dead(key)
}

fn (c &ColdRefs) alias_dead_h(name string, h u64) bool {
	if c.raw != unsafe { nil } {
		return name in c.raw.adead
	}
	if c.nda == 0 {
		return false
	}
	if cold_ddf_on() {
		f := c.dead_alias_filter()
		if f > 1 && !cold_ddf_has(f, h) {
			return false
		}
	}
	cold_dead_search_count()
	return c.alias_dead(name)
}
