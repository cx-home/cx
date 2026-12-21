module store

import hash.crc32
import os

// P25X (cx-private#2037, pp2037-p25xa): the merged wide overflow FOLDED into
// the blocked base. A blocked sub-table (CX_2037_SFSMALL) takes a key's first
// bucket from the high 32 bits of its hash and its fingerprint from bits
// 32-39, so a wide overflow entry (those 32 bits and the slot) holds all a
// cuckoo insert needs; the second bucket is in the first one's block. An
// image write streams the host sub-table block by block (1 KiB) and inserts
// each block's overflow entries there (the kicks stay in the block; an entry
// left homeless goes to the stash) — the image has no stored overflow and a
// key reads ONE block a table. The host is sized for 75 % (sfp_blk_load); a
// fold that would pass sfp_fold_max of its places is not made (the image
// stores the overflow apart, as F3, until the table is rebuilt).
const sfp_fold_max = 85

struct SfbFold {
mut:
	host  int   // the host's index in the snapshot's sub-tables
	mem   []u64 // the merged overflow entries, in h32 order, each once
	stash []u64 // the host's stash after the fold
	n     int   // the host's bucket entries after the fold
}

@[inline]
fn sfp_fpb(h32 u64) u16 {
	f := u16(h32 & 0xff)
	return if f == 0 { u16(1) } else { f }
}

@[inline]
fn sfb_b1(h32 u64, nbk u64) u64 {
	return (h32 * nbk) >> 32
}

@[inline]
fn sfb_alt(b u64, fp u16) u64 {
	return b ^ (sfp_mix(fp) % (sfp_blk - 1) + 1)
}

@[inline]
fn sfb_put(mut c []u16, at0 int, e u16) bool {
	for j in 0 .. sfp_bucket {
		if c[at0 + j] == 0 {
			c[at0 + j] = e
			return true
		}
	}
	return false
}

// sfb_insert — `ents` (one block's, block `bi`) into that block, whose
// buckets start at c[cat]; homeless entries to `stash`. Deterministic (the
// kicks' rng is the block's), so a dry pass and the write agree. Answers the
// bucket entries added.
fn sfb_insert(mut c []u16, cat int, bi u64, nbk u64, ents []u64, mut stash []u64) int {
	base := bi * sfp_blk
	mut rng := (bi + 1) * 0x9e3779b97f4a7c15
	mut added := 0
	for x in ents {
		h32 := sfw_h32(x)
		fp := sfp_fpb(h32)
		mut e := (fp << 8) | u16(x & 0xff)
		mut b := sfb_b1(h32, nbk)
		if sfb_put(mut c, cat + int(b - base) * sfp_bucket, e)
			|| sfb_put(mut c, cat + int(sfb_alt(b, fp) - base) * sfp_bucket, e) {
			added++
			continue
		}
		mut ok := false
		for _ in 0 .. sfp_max_kicks {
			rng ^= rng << 13
			rng ^= rng >> 7
			rng ^= rng << 17
			at := cat + int(b - base) * sfp_bucket + int(rng % sfp_bucket)
			v := c[at]
			c[at] = e
			e = v
			b = sfb_alt(b, u16(e >> 8))
			if sfb_put(mut c, cat + int(b - base) * sfp_bucket, e) {
				ok = true
				break
			}
		}
		if ok {
			added++
		} else {
			stash << (b << 16) | u64(e)
		}
	}
	return added
}

const sfb_chunk_blocks = 1024 // 1 MiB of blocks a read

// sfb_chunk — blocks [b0, b0 + nb) of sub-table `s` into `c` (u16 entries)
fn sfb_chunk(s SfsSub, b0 u64, nb int, mut c []u16) bool {
	n := nb * int(sfp_blk) * sfp_bucket * 2
	off := i64(b0) * i64(sfp_blk) * sfp_bucket * 2
	if s.sf != unsafe { nil } {
		return cold_pread(s.sf.fd, c.data, n, s.foff + off) == n
	}
	unsafe { vmemcpy(c.data, &u8(s.ptr) + off, n) }
	return true
}

// sfb_walk — the fold over the host's blocks: each chunk read, its blocks'
// entries inserted, then (`write`) written to `out` with its CRC carried in
// `ec`. Answers the bucket entries added, the stash after, and the CRC.
fn sfb_walk(h SfsSub, mem []u64, write bool, mut out os.File, ec0 u32) !(int, []u64, u32) {
	ieee := crc32.new(crc32.ieee)
	nblk := h.nbk / sfp_blk
	mut c := []u16{len: sfb_chunk_blocks * int(sfp_blk) * sfp_bucket}
	mut stash := h.stash.clone()
	mut added := 0
	mut ei := 0
	mut ec := ec0
	for b0 := u64(0); b0 < nblk; b0 += sfb_chunk_blocks {
		nb := if nblk - b0 < sfb_chunk_blocks { int(nblk - b0) } else { sfb_chunk_blocks }
		last := b0 + u64(nb)
		touched := ei < mem.len && sfb_b1(sfw_h32(mem[ei]), h.nbk) / sfp_blk < last
		if touched || write {
			if !sfb_chunk(h, b0, nb, mut c) {
				return error('host sub-table unreadable')
			}
		}
		if touched {
			for ei < mem.len {
				bi := sfb_b1(sfw_h32(mem[ei]), h.nbk) / sfp_blk
				if bi >= last {
					break
				}
				mut ej := ei + 1
				for ej < mem.len && sfb_b1(sfw_h32(mem[ej]), h.nbk) / sfp_blk == bi {
					ej++
				}
				added += sfb_insert(mut c, int(bi - b0) * int(sfp_blk) * sfp_bucket, bi, h.nbk,
					mem[ei..ej], mut stash)
				ei = ej
			}
		}
		if write {
			raw := sfilt_bytes_view(c.data, nb * int(sfp_blk) * sfp_bucket * 2)
			ec = ieee.update(ec, raw)
			out.write(raw)!
		}
	}
	if ei != mem.len {
		return error('overflow entries past the host')
	}
	return added, stash, ec
}

// sfb_fold_plan — the fold of `sn`'s in-memory overflow into its largest
// blocked sub-table, its stash and entries counted by a dry pass; none when
// the snapshot is not all blocked, holds a stored overflow, or the host
// would pass sfp_fold_max
fn sfb_fold_plan(sn SfsSnap) ?SfbFold {
	if sn.wide.len == 0 || sn.subs.len == 0 || sn.subs.any(!it.blk)
		|| sn.wide.any(it.sf != unsafe { nil }) {
		return none
	}
	mut host := 0
	for i, s in sn.subs {
		if s.nbk > sn.subs[host].nbk {
			host = i
		}
	}
	h := sn.subs[host]
	if h.nbk % sfp_blk != 0 {
		return none
	}
	mut all := []u64{}
	for w in sn.wide {
		ws := unsafe { &u64(w.ptr) }
		for i in 0 .. int(w.nbk) {
			e := unsafe { ws[i] }
			if e != 0 {
				all << e
			}
		}
	}
	if all.len == 0 {
		return none
	}
	all.sort()
	mut mem := []u64{cap: all.len}
	for e in all {
		if mem.len == 0 || mem[mem.len - 1] != e {
			mem << e
		}
	}
	if i64(h.n + mem.len) * 100 > i64(h.nbk) * sfp_bucket * sfp_fold_max {
		return none
	}
	mut dry := os.File{}
	added, stash, _ := sfb_walk(h, mem, false, mut dry, 0) or {
		return none
	}
	return SfbFold{
		host:  host
		mem:   mem
		stash: stash
		n:     h.n + added
	}
}
