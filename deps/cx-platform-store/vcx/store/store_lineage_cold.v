@[has_globals]
module store

import sync.stdatomic
import os
import cxstore

// store_lineage_cold.v — the COLD tier of a local store's lineage sidecar
// (cx-platform-store#15).
//
// The sidecar (store_lineage.v) is every act the store ever recorded, and a
// boot used to parse all of it and fold it against the whole loaded state.
// When a cxpack store takes a refs checkpoint it now SEALS its lineage at
// the same point: every act so far is written as one binary image read in
// place (acts by index, stream heads by binary search), the sidecar restarts
// as header + epoch + floors + a `C` record naming the image and the refs
// checkpoint it was sealed with, and later acts append to it as before. A
// boot whose refs checkpoint is the one the seal names trusts the image —
// the fold matched when the two were written together — and verifies only
// the acts since against the refs changed since (store_refs.v's hot tier);
// any mismatch falls back to the honest reseed, exactly as before. Feeds
// read the one act sequence through store_adv_len / store_adv_at (cold
// prefix, then the in-memory tail), so positions, cursors and indexes are
// unchanged.
//
// SEGMENTS. A seal writes only the acts since the previous one, as a new
// segment image; the sidecar's `G` records name the earlier segments in
// order and its `C` record the newest. Two adjacent segments merge (one
// image, the acts concatenated, the newer heads winning) while the older
// is no more than twice the newer, so a sealed lineage is O(log) segments
// and an act is rewritten O(log) times — a seal at every refs level
// (store_cxpack_refs.v) costs what changed, not the history.
//
// Layout of `.cxstore-lineage-<generation>` (little-endian):
//   "CXLIN001"
//   u64 nacts, u64 nheads, u64 off_act_index, u64 off_head_index
//   (CXLIN004: then u64 off_filter)
//   acts:  u8 plane (0 docs, 1 refs, 2 aliases), u8 kind (0 insert,
//          1 retract, 2 advance, 3 erase), u64 pos, u8 rootlen, root,
//          u32 nlen, name, u32 hlen, hash
//   heads: u32 klen, key, u64 pos
//   act index  u64[nacts]  record offsets, in act order
//   head index u64[nheads] record offsets, sorted by stream key
//   (CXLIN004) the stream-key filter: u64 bit count, its words
//   the block table and trailer (store_cold_image.v): checked block by
//   block on first touch

const lin_cold_magic = 'CXLIN001'

// CXLIN002 (cx-private#784; store.md §10.1, "Digests are stored as 32 bytes")
// is CXLIN001 with one change: an act's hash that is a sha2-256 address is
// stored as its 32 bytes, its u32 length reading 0xFFFFFFFF. CXLIN001 images
// still open.
const lin_cold_magic2 = 'CXLIN002'
// CXLIN003 (cx-platform-store#27) is CXLIN002 with each act's position on
// its plane's one stream (u64, after `pos`; 0 off the aliases plane). An
// older image's aliases-plane acts are numbered at open, in order
// (lin_stack_of), as an older sidecar's are at load.
const lin_cold_magic3 = 'CXLIN003'
// CXLIN004 (cx-platform-store#17; store.md §10.1 Lineage images) is CXLIN003
// with a fifth header field: the offset of a Bloom filter over the image's
// stream keys (the refs images' form, store_refs_cold.v), written after the
// head index. A seal at every refs level leaves one segment per merge cap of
// history, and every new alias's first act asks each segment for its stream's
// head: the filter rules a segment that never advanced the stream out in 7
// probes instead of a binary search through its head index.
const lin_cold_magic4 = 'CXLIN004'
// CXLIN005 (cx-private#2037 LEVERS P9X, switch CX_2037_KIDX;
// store_kidx_2037.v) is CXLIN004 with a KEYED head index: each entry is the
// stream key's 8 bytes past the index's common prefix (u64, big-endian
// order) and then the head record's offset, and a sixth header field holds
// the offset of that prefix (u16 length + bytes, after the filter). A head
// search compares in the index and reads a record only where the 8 bytes are
// equal. CXLIN004 and older images still open and are searched as before.
const lin_cold_magic5 = 'CXLIN005'
const lin_cold_head5 = 8 + 6 * 8
const lin_hash_digest = u32(0xffffffff)
const lin_cold_head = 8 + 4 * 8
const lin_cold_head4 = 8 + 5 * 8
const lin_cold_prefix = '.cxstore-lineage-'
const lin_planes = ['docs', 'refs', 'aliases']
const lin_kinds = ['insert', 'retract', 'advance', 'erase']

@[heap]
struct LinCold {
mut:
	im      &ColdImage = unsafe { nil }
	// DESIGN-2037 M1 (B1): the head index's memoized search top (as ColdRefs)
	hm     u64
	hclaim u64
	nacts   int
	nheads  int
	ai      int
	hi      int
	v2      bool // CXLIN002: a hash length of 0xFFFFFFFF is a 32-byte digest
	v3      bool // CXLIN003: each act carries its plane position
	fo      int  // CXLIN004: the stream-key filter's offset, 0 for none
	// CXLIN005 (P9X): a keyed head index of `hstr` bytes an entry, the record
	// offset at `hoff`; `kx` = searched by its keys; `hkp` its run prefixes
	v5   bool
	hstr int = 8
	hoff int
	kx   bool
	hpo  int // CXLIN005: the head index's prefix section, its block, its askers
	hkp  u64
	hkc  u64
	// an older image's aliases-plane acts, numbered at open: act index →
	// plane position, and the plane's head after the image
	old_ppos map[int]i64
	old_head i64
	// cx-platform-store#26: the aliases-plane head of a CXLIN003+ image, read
	// from it once (a sealed segment never changes; every stack build asks)
	plane_h     i64
	plane_known bool
	// cx-private#2037 P26X (2): a freeze's lineage tail not yet encoded — its
	// acts and stream heads as they were (CX_2037_LEADIO=1); the checkpoint
	// job encodes it off the store lock and its adopt swaps in the encoded
	// segment. Read through act / head / heads / head_keys_prefixed only.
	raw &LinRaw = unsafe { nil }
}

@[heap]
struct LinRaw {
	acts []StoreAdvance
mut:
	pos map[string]i64
	sc  LinEncScratch // the store's lineage encode scratch (ms.ck_lin), lent to the job
}

// lin_cold_raw — the segment a freeze hands its tail over as (P26X (2)): the
// acts and the heads moved, not copied
fn lin_cold_raw(acts []StoreAdvance, mut pos map[string]i64) &LinCold {
	mut r := &LinRaw{
		acts: acts
	}
	r.pos = pos.move()
	return &LinCold{
		raw:    r
		nacts:  acts.len
		nheads: r.pos.len
		v2:     true
		v3:     true
	}
}

// lin_raw_encode — the image of a raw segment (as the freeze encoded it)
fn lin_raw_encode(rp &LinRaw) []u8 {
	if !cklean_on() {
		return lin_encode(LinActs{ tail: rp.acts }, rp.pos)
	}
	mut r := unsafe { rp }
	r.sc.img = []u8{}
	r.sc.want = lin_ck_want(r.acts, r.pos)
	lin_encode_into(mut r.sc, LinActs{ tail: r.acts }, r.pos)
	img := r.sc.img
	r.sc.img = []u8{}
	r.sc.want = 0
	return img
}

__global (
	// cx-platform-store#26: segment plane heads read from an image (lin_stack_of)
	g_lin_plane_head_reads u64
)

// plane_head answers the segment's aliases-plane head, from its image the
// first time it is asked.
fn (mut c LinCold) plane_head() i64 {
	if !c.plane_known {
		c.plane_h = c.head(store_alias_plane_key)
		c.plane_known = true
		g_lin_plane_head_reads++
	}
	return c.plane_h
}

// LinActs is the act sequence an image is encoded from: the in-memory tail
// since the last seal, or two sealed segments read in order. A plain struct,
// never a closure — a V closure's captured context is uncollectable (pinned
// for the life of the process with everything it reaches), so the former
// `fn [tail]` / `fn [lo, hi, n]` getters kept every seal's whole act list and
// both merged segments alive: a long-running writer grew with every seal it
// ever took (cx-platform-store#16).
struct LinActs {
	tail []StoreAdvance
	lo   &LinCold = unsafe { nil }
	hi   &LinCold = unsafe { nil }
}

fn (s LinActs) len() int {
	if s.lo != unsafe { nil } {
		return s.lo.nacts + s.hi.nacts
	}
	return s.tail.len
}

fn (s LinActs) at(i int) StoreAdvance {
	if s.lo != unsafe { nil } {
		return if i < s.lo.nacts { s.lo.act(i) } else { s.hi.act(i - s.lo.nacts) }
	}
	return s.tail[i]
}

// LinEncScratch is the working memory of one segment encode: the image and
// its offset and filter lists. A bulk session holds one and every seal of the
// session fills it again (cx-platform-store#99 slice 3b); the image is good
// until the next encode into the same scratch.
struct LinEncScratch {
mut:
	img      []u8
	act_off  []i64
	head_off []i64
	kh       []u64
	// P23X (CX_2037_CKLEAN): when set, the image's capacity (an upper bound
	// of its size), not the estimate and its quarter of slack
	want int
}

fn lin_encode(acts LinActs, heads map[string]i64) []u8 {
	mut sc := LinEncScratch{}
	lin_encode_into(mut sc, acts, heads)
	return sc.img
}

// lin_encode_into builds the image in sc.img, reusing sc's lists when they
// are large enough
fn lin_encode_into(mut sc LinEncScratch, acts LinActs, heads map[string]i64) {
	want := if sc.want > 0 { sc.want } else { lin_cold_head4 + acts.len() * 120 + heads.len * 66 }
	if sc.img.cap < want {
		sc.img = []u8{cap: if sc.want > 0 { want } else { want + want / 4 }}
	} else {
		sc.img.clear()
	}
	sc.act_off.clear()
	sc.head_off.clear()
	sc.kh.clear()
	lin_encode_fill(mut sc.img, mut sc.act_off, mut sc.head_off, mut sc.kh, acts, heads)
}

fn lin_encode_fill(mut b []u8, mut act_off []i64, mut head_off []i64, mut kh []u64, acts LinActs, heads map[string]i64) {
	acts_len := acts.len()
	// P9X: a keyed head index (CXLIN005) while CX_2037_KIDX is on
	kx := kidx_on()
	b << if kx { lin_cold_magic5.bytes() } else { lin_cold_magic4.bytes() }
	nhw := if kx { 6 } else { 5 }
	for _ in 0 .. nhw {
		cold_put_u64(mut b, 0)
	}
	for i in 0 .. acts_len {
		a := acts.at(i)
		act_off << i64(b.len)
		cxstore.bytes_put_u8(mut b, u8(lin_planes.index(a.plane)))
		cxstore.bytes_put_u8(mut b, u8(lin_kinds.index(a.kind)))
		cold_put_u64(mut b, a.pos)
		cold_put_u64(mut b, a.ppos)
		cxstore.bytes_put_u8(mut b, u8(a.root.len))
		cxstore.bytes_put(mut b, a.root)
		refs_put_u32(mut b, a.name.len)
		cxstore.bytes_put_ptr(mut b, a.name.str, a.name.len)
		// the digest is written straight into the image (address_digest
		// answered a fresh 32-byte list an act)
		h0 := b.len
		refs_put_u32(mut b, int(lin_hash_digest))
		unsafe { b.grow_len(32) }
		if !cxstore.address_digest_at(a.hash, mut b, h0 + 4) {
			b.trim(h0)
			refs_put_u32(mut b, a.hash.len)
			cxstore.bytes_put_ptr(mut b, a.hash.str, a.hash.len)
		}
	}
	mut keys := heads.keys()
	keys.sort()
	for k in keys {
		head_off << i64(b.len)
		refs_put_u32(mut b, k.len)
		cxstore.bytes_put_ptr(mut b, k.str, k.len)
		cold_put_u64(mut b, heads[k] or { 0 })
	}
	ai := b.len
	for o in act_off {
		cold_put_u64(mut b, o)
	}
	mut hvals := []u64{}
	mut hpres := []string{}
	mut hstarts := []int{}
	if kx {
		hvals, hpres, hstarts = kidx_keys_encode(keys)
	}
	hi := b.len
	for x, o in head_off {
		if kx {
			cold_put_u64(mut b, i64(hvals[x]))
		}
		cold_put_u64(mut b, o)
	}
	fo := b.len
	for k in keys {
		kh << cold_name_hash(k)
	}
	cold_filter_put(mut b, kh)
	if kx {
		cold_set_u64(mut b, 48, b.len)
		kidx_put_pres(mut b, hpres, hstarts)
	}
	cold_set_u64(mut b, 8, acts_len)
	cold_set_u64(mut b, 16, keys.len)
	cold_set_u64(mut b, 24, ai)
	cold_set_u64(mut b, 32, hi)
	cold_set_u64(mut b, 40, fo)
	cold_seal_image(mut b)
}

// lin_merge answers the image of two adjacent sealed segments merged: the
// older's acts, then the newer's, and every stream's head (the newer's
// winning). Two CXLIN003/CXLIN004 segments store their act records alike, so
// the merge copies each segment's act records as one run of bytes and
// merge-joins their sorted head indexes (cx-platform-store#17: the act-by-act
// decode and encode, and the two heads maps, were a seventh of a bulk load's
// time). Its image is lin_encode's, byte for byte (store_lineage_merge_test.v).
// An older segment takes the act-by-act path.
fn lin_merge(lo &LinCold, hi &LinCold) []u8 {
	// a closed ColdSpill writes nothing, so lin_merge_to has no error to raise
	mut sp := ColdSpill{}
	return lin_merge_to(lo, hi, mut sp) or { []u8{} }
}

// lin_merge_to writes the merged image into `sp`: an open ColdSpill streams it
// to its file (answering no bytes, the image's name in sp.sum), a closed one
// leaves it in the answer (cx-platform-store#17)
fn lin_merge_to(lo &LinCold, hi &LinCold, mut sp ColdSpill) ![]u8 {
	// a cached segment is read whole through a mapping of its own, dropped
	// when the merge ends (cx-private#2037 M1)
	lv := lo.scan_view()
	hv := hi.scan_view()
	defer {
		lv.walk_end(lo)
		hv.walk_end(hi)
	}
	// cx-platform-store#99 slice 6c: the merge's big offset and hash lists
	// stand outside the collected heap and are freed here (lin_off_i64s)
	mut off := []voidptr{}
	img := lin_merge_to0(lv, hv, mut sp, mut off) or {
		cold_off_free(mut off)
		return err
	}
	cold_off_free(mut off)
	return img
}

fn lin_merge_to0(lo &LinCold, hi &LinCold, mut sp ColdSpill, mut off []voidptr) ![]u8 {
	if !lo.v3 || !hi.v3 {
		mut hd := lo.heads()
		for k, v in hi.heads() {
			hd[k] = v
		}
		img := lin_encode(LinActs{ lo: lo, hi: hi }, hd)
		if sp.on {
			sp.write(img)!
			sp.sum = '${u32(cold_u32(img, img.len - 4)):08x}'
			return []u8{}
		}
		return img
	}
	nacts := lo.nacts + hi.nacts
	mut b := []u8{cap: sp.buf_cap(lin_cold_head4 + lo.im.body + hi.im.body)}
	// P9X: a keyed head index (CXLIN005) while CX_2037_KIDX is on
	kx := kidx_on()
	b << if kx { lin_cold_magic5.bytes() } else { lin_cold_magic4.bytes() }
	nhw := if kx { 6 } else { 5 }
	for _ in 0 .. nhw {
		cold_put_u64(mut b, 0)
	}
	// P23X (CX_2037_CKLEAN): an act's new offset is its old one plus its
	// segment's shift, read again from the segment when the index is written —
	// not held, 8 B an act
	lean := cklean_on()
	mut act_off := if lean { []i64{} } else { lin_off_i64s(nacts, mut off) }
	mut shift := [i64(0), i64(0)]
	for ci, c in [lo, hi] {
		if c.nacts == 0 {
			continue
		}
		start := int(c.im.u64(c.ai))
		end := if c.nheads > 0 { c.head_rec(0) } else { c.ai }
		base := sp.pos(b) - i64(start)
		shift[ci] = base
		if !lean {
			for i in 0 .. c.nacts {
				act_off << c.im.u64(c.ai + 8 * i) + base
			}
		}
		// appended from the image in place (a cached one's view: in 1 MiB reads)
		sp.put_image_run(mut b, c.im, start, end)!
	}
	mut head_off := lin_off_i64s(lo.nheads + hi.nheads, mut off)
	mut kh := lin_off_u64s(lo.nheads + hi.nheads, mut off)
	mut kenc := if kx { lin_off_u64s(lo.nheads + hi.nheads, mut off) } else { []u64{} }
	mut kr := kidx_lin_runs()
	mut i := 0
	mut j := 0
	// P23X (CX_2037_CKLEAN): a cached segment's head key is read into one of
	// two buffers the merge holds, not built as a new string twice a head
	mut bi := []u8{}
	mut bj := []u8{}
	mut ki := if lo.nheads > 0 { lo.head_key_lean(0, lean, mut bi) } else { '' }
	mut kj := if hi.nheads > 0 { hi.head_key_lean(0, lean, mut bj) } else { '' }
	for i < lo.nheads || j < hi.nheads {
		// the newer segment's head wins a stream both advanced
		take_lo := j >= hi.nheads || (i < lo.nheads && ki < kj)
		both := i < lo.nheads && j < hi.nheads && ki == kj
		k := if take_lo { ki } else { kj }
		pos := if take_lo { lo.head_pos(i) } else { hi.head_pos(j) }
		head_off << sp.pos(b)
		refs_put_u32(mut b, k.len)
		cxstore.bytes_put_ptr(mut b, k.str, k.len)
		cold_put_u64(mut b, pos)
		kh << cold_name_hash(k)
		if kx {
			kr.add(k, mut kenc)
		}
		sp.spill(mut b)!
		if take_lo || both {
			i++
			ki = if i < lo.nheads { lo.head_key_lean(i, lean, mut bi) } else { '' }
		}
		if !take_lo {
			j++
			kj = if j < hi.nheads { hi.head_key_lean(j, lean, mut bj) } else { '' }
		}
	}
	ai := sp.pos(b)
	if lean {
		for ci, c in [lo, hi] {
			for x in 0 .. c.nacts {
				cold_put_u64(mut b, c.im.u64(c.ai + 8 * x) + shift[ci])
				sp.spill(mut b)!
			}
		}
	} else {
		for o in act_off {
			cold_put_u64(mut b, o)
			sp.spill(mut b)!
		}
	}
	if kx {
		kr.flush(mut kenc)
	}
	hix := sp.pos(b)
	for x, o in head_off {
		if kx {
			cold_put_u64(mut b, i64(kenc[x]))
		}
		cold_put_u64(mut b, o)
		sp.spill(mut b)!
	}
	fo := sp.pos(b)
	cold_filter_put(mut b, kh)
	sp.spill(mut b)!
	if kx {
		sp.set_u64(mut b, 48, sp.pos(b))
		kidx_put_pres(mut b, kr.pres, kr.starts)
		sp.spill(mut b)!
	}
	sp.set_u64(mut b, 8, nacts)
	sp.set_u64(mut b, 16, head_off.len)
	sp.set_u64(mut b, 24, ai)
	sp.set_u64(mut b, 32, hix)
	sp.set_u64(mut b, 40, fo)
	sp.seal(mut b)!
	if sp.on {
		return []u8{} // streamed: the file holds it
	}
	return b
}

// lin_merge_group answers the image of k adjacent sealed segments (oldest
// first) merged in ONE pass (cx-platform-store#26): every segment's act
// records copied once, oldest first, and every stream's head with the newest
// segment's winning — the image the pairwise merges write one after the other,
// merge(merge(merge(s0, s1), s2), …), byte for byte
// (store_lineage_merge_test.v). A group holding a pre-CXLIN003 segment merges
// pairwise.
fn lin_merge_group(cs []&LinCold) []u8 {
	mut sp := ColdSpill{}
	return lin_merge_group_to(cs, mut sp) or { []u8{} }
}

// lin_merge_group_to writes the group's merged image into `sp` as lin_merge_to
// writes a pair's
fn lin_merge_group_to(cs0 []&LinCold, mut sp ColdSpill) ![]u8 {
	// cached segments are read whole through mappings of their own
	// (cx-private#2037 M1)
	cs := cs0.map(it.scan_view())
	defer {
		for i, v in cs {
			v.walk_end(cs0[i])
		}
	}
	mut off := []voidptr{}
	img := lin_merge_group_to0(cs, mut sp, mut off) or {
		cold_off_free(mut off)
		return err
	}
	cold_off_free(mut off)
	return img
}

fn lin_merge_group_to0(cs []&LinCold, mut sp ColdSpill, mut off []voidptr) ![]u8 {
	if cs.len == 2 {
		return lin_merge_to(cs[0], cs[1], mut sp)
	}
	for c in cs {
		if !c.v3 {
			// an older segment: the pairwise merges, act by act
			mut img := lin_merge(cs[0], cs[1])
			for x in 2 .. cs.len {
				mut acc := lin_cold_mem(img, 'lin-group-${x}')!
				img = lin_merge(acc, cs[x])
				acc.close()
			}
			if sp.on {
				sp.write(img)!
				sp.sum = '${u32(cold_u32(img, img.len - 4)):08x}'
				return []u8{}
			}
			return img
		}
	}
	mut nacts := 0
	mut body := 0
	mut nheads := 0
	for c in cs {
		nacts += c.nacts
		body += c.im.body
		nheads += c.nheads
	}
	mut b := []u8{cap: sp.buf_cap(lin_cold_head4 + body)}
	// P9X: a keyed head index (CXLIN005) while CX_2037_KIDX is on
	kx := kidx_on()
	b << if kx { lin_cold_magic5.bytes() } else { lin_cold_magic4.bytes() }
	nhw := if kx { 6 } else { 5 }
	for _ in 0 .. nhw {
		cold_put_u64(mut b, 0)
	}
	mut act_off := lin_off_i64s(nacts, mut off)
	for c in cs {
		if c.nacts == 0 {
			continue
		}
		start := int(c.im.u64(c.ai))
		end := if c.nheads > 0 { c.head_rec(0) } else { c.ai }
		base := sp.pos(b) - i64(start)
		for i in 0 .. c.nacts {
			act_off << c.im.u64(c.ai + 8 * i) + base
		}
		sp.put_image_run(mut b, c.im, start, end)!
	}
	// the k-way merge-join of the sorted head indexes: the least key next, the
	// newest segment holding it wins, every segment holding it moves on
	mut head_off := lin_off_i64s(nheads, mut off)
	mut kh := lin_off_u64s(nheads, mut off)
	mut kenc := if kx { lin_off_u64s(nheads, mut off) } else { []u64{} }
	mut kr := kidx_lin_runs()
	mut at := []int{len: cs.len}
	mut keys := []string{len: cs.len}
	for x, c in cs {
		if c.nheads > 0 {
			keys[x] = c.head_key_view(0)
		}
	}
	for {
		mut win := -1
		for x, c in cs {
			if at[x] >= c.nheads {
				continue
			}
			if win < 0 || keys[x] <= keys[win] {
				win = x
			}
		}
		if win < 0 {
			break
		}
		k := keys[win]
		pos := cs[win].head_pos(at[win])
		head_off << sp.pos(b)
		refs_put_u32(mut b, k.len)
		cxstore.bytes_put_ptr(mut b, k.str, k.len)
		cold_put_u64(mut b, pos)
		kh << cold_name_hash(k)
		if kx {
			kr.add(k, mut kenc)
		}
		sp.spill(mut b)!
		for x, c in cs {
			if x != win && (at[x] >= c.nheads || keys[x] != k) {
				continue
			}
			at[x]++
			keys[x] = if at[x] < c.nheads { c.head_key_view(at[x]) } else { '' }
		}
	}
	ai := sp.pos(b)
	for o in act_off {
		cold_put_u64(mut b, o)
		sp.spill(mut b)!
	}
	if kx {
		kr.flush(mut kenc)
	}
	hix := sp.pos(b)
	for x, o in head_off {
		if kx {
			cold_put_u64(mut b, i64(kenc[x]))
		}
		cold_put_u64(mut b, o)
		sp.spill(mut b)!
	}
	fo := sp.pos(b)
	cold_filter_put(mut b, kh)
	sp.spill(mut b)!
	if kx {
		sp.set_u64(mut b, 48, sp.pos(b))
		kidx_put_pres(mut b, kr.pres, kr.starts)
		sp.spill(mut b)!
	}
	sp.set_u64(mut b, 8, nacts)
	sp.set_u64(mut b, 16, head_off.len)
	sp.set_u64(mut b, 24, ai)
	sp.set_u64(mut b, 32, hix)
	sp.set_u64(mut b, 40, fo)
	sp.seal(mut b)!
	if sp.on {
		return []u8{}
	}
	return b
}

// lin_seal_merge_group answers how many of the top segments (act counts
// `sizes`, oldest first) a seal merges next, 0 for none: the refs levels'
// group policy (store_columnar_merge_group, cx-platform-store#26) — the group
// grows down from the top while the next segment holds no more than the group
// above it (10 % slack) under the cold cap, and merges at five segments, so an
// act is copied about three times on its way to the cap where pairs copied it
// once per doubling
fn lin_seal_merge_group(sizes []int, cap int) int {
	return store_columnar_merge_group(sizes, cap)
}

// head_key / head_pos — the i-th head record (in stream-key order).
// head_rec — the offset of the i-th head record in key order
@[inline]
fn (c &LinCold) head_rec(i int) int {
	return int(c.im.u64(c.hi + c.hstr * i + c.hoff))
}

fn (c &LinCold) head_key(i int) string {
	rec := c.head_rec(i)
	return c.im.text(rec + 4, c.im.u32(rec))
}

// head_key_lean — head_key_view; with `lean` a cached segment's key is read
// into `buf` (grown when short) and answered as a view of it, valid until
// `buf` is next written (P23X)
fn (c &LinCold) head_key_lean(i int, lean bool, mut buf []u8) string {
	if !lean || !c.im.cached {
		return c.head_key_view(i)
	}
	rec := c.head_rec(i)
	n := c.im.u32(rec)
	if buf.len < n {
		buf = []u8{len: if n < 128 { 128 } else { n + n / 2 }}
	}
	if n > 0 {
		c.im.cread(rec + 4, n, buf.data)
	}
	return unsafe { tos(&u8(buf.data), n) }
}

// head_key_view is head_key without a copy: the key's bytes in the mapped
// image, for a merge that writes each key once and keeps none
// (cx-platform-store#26: a string per head per merge was a merge's garbage)
fn (c &LinCold) head_key_view(i int) string {
	if c.im.cached {
		return c.head_key(i)
	}
	rec := c.head_rec(i)
	n := c.im.u32(rec)
	c.im.ensure(rec + 4, n)
	return unsafe { tos(&u8(c.im.data.data) + rec + 4, n) }
}

fn (c &LinCold) head_pos(i int) i64 {
	rec := c.head_rec(i)
	return c.im.u64(rec + 4 + c.im.u32(rec))
}

fn lin_cold_open(path string, want string) !&LinCold {
	im := cold_image_open(path, want, 'lineage image')!
	return lin_cold_on(im, os.base(path))
}

// lin_cold_mem — a segment whose image is still only in memory (#784 S2b).
fn lin_cold_mem(img []u8, name string) !&LinCold {
	im := cold_image_mem(img, name)!
	return lin_cold_on(im, name)
}

fn lin_cold_on(img &ColdImage, name string) !&LinCold {
	mut im := img
	magic := im.text(0, 8)
	if magic != lin_cold_magic && magic != lin_cold_magic2 && magic != lin_cold_magic3
		&& magic != lin_cold_magic4 && magic != lin_cold_magic5 {
		im.close()
		return error('lineage image ${name} has a bad magic')
	}
	v5 := magic == lin_cold_magic5
	v4 := magic == lin_cold_magic4 || v5
	mut c := &LinCold{
		im: im
		v2: magic != lin_cold_magic
		v3: magic == lin_cold_magic3 || v4
		v5: v5
	}
	if v5 {
		c.hstr = 16
		c.hoff = 8
	}
	body := im.body
	c.nacts = int(im.u64(8))
	c.nheads = int(im.u64(16))
	c.ai = int(im.u64(24))
	c.hi = int(im.u64(32))
	head := if v5 {
		lin_cold_head5
	} else if v4 {
		lin_cold_head4
	} else {
		lin_cold_head
	}
	if v4 {
		c.fo = int(im.u64(40))
	}
	if c.nacts < 0 || c.nheads < 0 || c.ai < head || c.ai + 8 * c.nacts > body
		|| c.hi + c.hstr * c.nheads > body
		|| (v4 && (c.fo < c.hi + c.hstr * c.nheads || c.fo + 8 > body)) {
		c.close()
		return error('lineage image ${name} is malformed (section bounds)')
	}
	if v5 {
		hp := int(im.u64(48))
		if hp <= 0 || hp + 4 > body {
			c.close()
			return error('lineage image ${name} is malformed (index prefix bounds)')
		}
		c.hpo = hp
		c.kx = kidx_on()
	}
	return c
}

// head_memo — the head index's memo (ColdRefs.doc_memo)
fn (c &LinCold) head_memo() u64 {
	if c.raw != unsafe { nil } {
		return 0
	}
	m := stdatomic.load_u64(&c.hm)
	if m != 0 || !c.im.cached || c.nheads <= cold_memo_n {
		return m
	}
	if !cold_claim_first(&c.hclaim) {
		return 0
	}
	nm := if c.v5 {
		cold_memo_new('') // keyed: each node holds its run's 8 bytes
	} else {
		cold_memo_new(cold_common_prefix(c.head_key(0), c.head_key(c.nheads - 1)))
	}
	stdatomic.store_u64(&c.hm, nm)
	return nm
}

fn (mut c LinCold) close() {
	c.raw = unsafe { nil }
	cold_memo_free(c.hm)
	c.hm = 0
	kidx_pre_free(c.hkp)
	c.hkp = 0
	c.hkc = 0
	if c.im != unsafe { nil } {
		mut im := c.im
		im.close()
	}
}

// act answers the i-th sealed act.
fn (c &LinCold) act(i int) StoreAdvance {
	if c.raw != unsafe { nil } {
		return c.raw.acts[i]
	}
	im := c.im
	mut p := int(im.u64(c.ai + 8 * i))
	plane := lin_planes[im.u8_at(p)]
	kind := lin_kinds[im.u8_at(p + 1)]
	pos := im.u64(p + 2)
	mut ppos := i64(0)
	if c.v3 {
		ppos = im.u64(p + 10)
		p += 8
	} else {
		ppos = c.old_ppos[i] or { i64(0) }
	}
	rl := int(im.u8_at(p + 10))
	root := im.raw(p + 11, rl)
	p += 11 + rl
	nl := im.u32(p)
	name := im.text(p + 4, nl)
	p += 4 + nl
	hl := im.u32(p)
	hash := if c.v2 && u32(hl) == lin_hash_digest { im.address(p + 4) } else { im.text(p + 4, hl) }
	return StoreAdvance{
		plane: plane
		kind:  kind
		name:  name
		hash:  hash
		root:  root
		pos:   pos
		ppos:  ppos
	}
}

// head answers the sealed head position of stream `key` (0 = none).
fn (c &LinCold) head(key string) i64 {
	return c.head_f(key, true)
}

// head_f — head, the segment's own filter probed only when `filt` (P8X)
fn (c &LinCold) head_f(key string, filt bool) i64 {
	return c.head_hf(key, cold_name_hash(key), filt)
}

// head_hf — head_f with the key's filter hash `hk` handed in (the stack's
// walk hashes the key once, not once a segment: P8X (1))
fn (c &LinCold) head_hf(key string, hk u64, filt bool) i64 {
	if c.raw != unsafe { nil } {
		return c.raw.pos[key]
	}
	if !c.v3 && key == store_alias_plane_key {
		return c.old_head
	}
	if filt && !cold_filter_has(c.im, c.fo, hk) {
		return 0
	}
	kidx_search()
	if c.kx {
		return c.head_kx(key)
	}
	mut lo := 0
	mut hi := c.nheads - 1
	hm := c.head_memo()
	memo := if hm != 0 && cold_memo_covers(hm, key) { cold_memo_pre(hm) } else { unsafe { &u64(nil) } }
	cpl := if hm != 0 { cold_memo_cpl(hm) } else { 0 }
	kp := if memo != unsafe { nil } { cold_memo_enc(key, cpl) } else { u64(0) }
	mut node := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		mut r := 0
		mut known := false
		if memo != unsafe { nil } && node < cold_memo_n {
			mv := stdatomic.load_u64(unsafe { memo + node })
			if mv == 0 {
				kidx_cls(kidx_record)
				stdatomic.store_u64(unsafe { memo + node }, cold_memo_enc(c.head_key(mid), cpl))
			} else if mv != kp {
				r = if mv < kp { -1 } else { 1 }
				known = true
			}
		}
		if !known {
			kidx_cls(kidx_index)
			rec := c.head_rec(mid)
			kidx_cls(kidx_record)
			kl := c.im.u32(rec)
			r = c.im.cmp(rec + 4, kl, key)
			if r == 0 {
				p := c.im.u64(rec + 4 + kl)
				kidx_cls(kidx_other)
				return p
			}
		}
		if r < 0 {
			lo = mid + 1
			node = 2 * node + 2
		} else {
			hi = mid - 1
			node = 2 * node + 1
		}
	}
	kidx_cls(kidx_other)
	return 0
}

fn (c &LinCold) heads() map[string]i64 {
	if store_counting {
		store_lin_heads_read += u64(c.nheads)
	}
	if c.raw != unsafe { nil } {
		return c.raw.pos.clone()
	}
	mut out := map[string]i64{}
	// every head in order, through a scan view (M1 (C))
	im := if c.im.cached { c.im.walk_view() } else { c.im }
	defer {
		im.walk_end(c.im)
	}
	for i in 0 .. c.nheads {
		rec := int(im.u64(c.hi + c.hstr * i + c.hoff))
		kl := im.u32(rec)
		out[im.text(rec + 4, kl)] = im.u64(rec + 4 + kl)
	}
	if !c.v3 && c.old_head > 0 {
		out[store_alias_plane_key] = c.old_head
	}
	return out
}

// head_keys_prefixed answers the stream keys of the heads under `prefix`
// (`refs/` at open), found by binary search over the sorted head index and
// read up to the first key past the prefix — never the whole index, which
// holds a head per alias (a journal entry each; cx-private#2033).
fn (c &LinCold) head_keys_prefixed(prefix string) []string {
	if c.raw != unsafe { nil } {
		mut ks := []string{}
		for k, _ in c.raw.pos {
			if k.starts_with(prefix) {
				ks << k
			}
		}
		ks.sort()
		return ks
	}
	mut lo := 0
	mut hi := c.nheads
	for lo < hi {
		mid := (lo + hi) / 2
		rec := c.head_rec(mid)
		if c.im.cmp(rec + 4, c.im.u32(rec), prefix) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	mut out := []string{}
	for i in lo .. c.nheads {
		rec := c.head_rec(i)
		kl := c.im.u32(rec)
		if kl < prefix.len || c.im.cmp(rec + 4, prefix.len, prefix) != 0 {
			break
		}
		out << c.im.text(rec + 4, kl)
	}
	return out
}

// ── the sealed segments ────────────────────────────────────────────────────

// LinStack is the sealed lineage: its segments, oldest first, the file and
// CRC of each, and the index of each segment's first act.
@[heap]
struct LinStack {
mut:
	segs  []&LinCold
	names []string
	sums  []string
	start []int
	nacts int
	// the stack filter over the capped segments' stream keys (store.md
	// §10.1; store_stack_filter.v)
	sfilt     &StackFilter = unsafe { nil }
	cov       []bool
	sfilt_off bool
	pv        PrecView // the precise table's slots -> this stack's segments (P8X)
	prep      &SfPrep = unsafe { nil } // P26X, as ColdStack.prep
}

fn lin_stack_of(segs []&LinCold, names []string, sums []string) &LinStack {
	mut st := &LinStack{
		segs:  segs
		names: names
		sums:  sums
	}
	// an older image's aliases-plane acts take the plane's next positions,
	// in order, after the segments before it (cx-platform-store#27)
	mut plane := i64(0)
	for mut sg in st.segs {
		st.start << st.nacts
		st.nacts += sg.nacts
		if sg.v3 {
			h := sg.plane_head()
			if h > plane {
				plane = h
			}
			continue
		}
		for i in 0 .. sg.nacts {
			if sg.act(i).plane == 'aliases' {
				plane++
				sg.old_ppos[i] = plane
			}
		}
		sg.old_head = plane
	}
	return st
}

fn (mut st LinStack) close() {
	if st.sfilt != unsafe { nil } {
		sfilt_job_wait(st.sfilt.job)
	}
	for mut sg in st.segs {
		sg.close()
	}
	st.segs = []
}

// act answers the i-th sealed act (a binary search over the segments).
fn (st &LinStack) act(i int) StoreAdvance {
	mut lo := 0
	mut hi := st.segs.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if st.start[mid] <= i {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return st.segs[lo].act(i - st.start[lo])
}

// head answers the sealed head of stream `key` (the newest segment that
// advanced it; 0 = none).
fn (st &LinStack) head(key string) i64 {
	hk := cold_name_hash(key)
	use := st.sfilt != unsafe { nil } && !st.sfilt_off
	prec := use && st.sfilt.pt != unsafe { nil }
	mut asked := false
	mut out := false
	mut plan := PrecPlan{}
	for i := st.segs.len - 1; i >= 0; i-- {
		if use && i < st.cov.len && st.cov[i] {
			if !asked {
				asked = true
				if prec {
					g_sfr_tab = 1
					plan = sfp_plan(st.sfilt.pt, &st.pv, hk)
					g_sfr_tab = 0
				} else {
					out = !sfilt_has(st.sfilt, hk)
				}
			}
			if out || (prec && !plan.reads(i)) {
				continue
			}
			sfp_count_read()
		}
		covp := prec && !plan.all && i < st.cov.len && st.cov[i]
		h := st.segs[i].head_hf(key, hk, !covp)
		if h > 0 {
			return h
		}
	}
	return 0
}

fn (st &LinStack) heads() map[string]i64 {
	mut out := map[string]i64{}
	for sg in st.segs {
		for k, v in sg.heads() {
			out[k] = v
		}
	}
	return out
}

// head_keys_prefixed answers the stream keys under `prefix` across the
// segments (each key once).
fn (st &LinStack) head_keys_prefixed(prefix string) []string {
	mut seen := map[string]bool{}
	mut out := []string{}
	for sg in st.segs {
		for k in sg.head_keys_prefixed(prefix) {
			if k !in seen {
				seen[k] = true
				out << k
			}
		}
	}
	return out
}

fn lin_holds(segs []&LinCold, c &LinCold) bool {
	for x in segs {
		if voidptr(x) == voidptr(c) {
			return true
		}
	}
	return false
}

// ── the act sequence and the stream heads, both tiers ─────────────────────

fn store_adv_len(ms &MemStore) int {
	if ms.lin_cold == unsafe { nil } {
		return ms.advances.len
	}
	return ms.lin_cold.nacts + ms.advances.len
}

fn store_adv_at(ms &MemStore, i int) StoreAdvance {
	if ms.lin_cold == unsafe { nil } {
		return ms.advances[i]
	}
	if i < ms.lin_cold.nacts {
		return ms.lin_cold.act(i)
	}
	return ms.advances[i - ms.lin_cold.nacts]
}

// store_adv_all materializes the whole act sequence (the whole-history
// passes: compaction, a from-empty replay, the reconcile walk).
fn store_adv_all(ms &MemStore) []StoreAdvance {
	if ms.lin_cold == unsafe { nil } {
		return ms.advances
	}
	mut out := []StoreAdvance{cap: store_adv_len(ms)}
	for i in 0 .. ms.lin_cold.nacts {
		out << ms.lin_cold.act(i)
	}
	out << ms.advances
	return out
}

fn store_adv_head(ms &MemStore, key string) i64 {
	return store_adv_head_k(ms, key, ColdKnown{})
}

// store_adv_head_k — store_adv_head with the stream's sealed head read ahead
// on the same lineage stack (cx-platform-store#26; ColdKnown)
//
// cx-platform-store#99: the in-memory position is read without an option — a
// missed `if p := m[key]` builds its error, a collected allocation each new
// stream of a batch. A position is 1 or more; a 0 read is a miss unless the
// map holds the key.
fn store_adv_head_k(ms &MemStore, key string, k ColdKnown) i64 {
	p := ms.adv_pos[key]
	if p != 0 || key in ms.adv_pos {
		return p
	}
	if ms.lin_cold != unsafe { nil } {
		if store_cold_known_on(k, voidptr(ms.lin_cold)) {
			return k.head
		}
		if ms.lin_memo != unsafe { nil } && voidptr(ms.lin_memo.st) == voidptr(ms.lin_cold) {
			if h := ms.lin_memo.heads[key] {
				return h
			}
		}
		cold_walk_count()
		return ms.lin_cold.head(key)
	}
	return 0
}

// LinMemo — the sealed heads of the lineage streams an append is about to
// advance, read on the store's lineage stack with the op-lock let go
// (jrn_speculate, cx-private#2037 W2). An alias's put advances its stream
// (`aliases/<name>`), whose sealed head is a probe of every kept segment's
// filter and a search of one: two an append (the entry's alias, the head
// alias), ~47 us of the ~230 the op-lock was held an append on a store of
// 10 M streams. As ColdMemo: an answer stands while the stack it was read on
// is the store's; a head advanced since is in adv_pos, which is asked first;
// at cold_memo_cap answers the memo starts afresh.
@[heap]
struct LinMemo {
mut:
	st    &LinStack = unsafe { nil }
	heads map[string]i64
}

// store_lin_memo_put keeps the sealed head `head` of stream `key`, read on
// lineage stack `st`. Under the op-lock.
fn store_lin_memo_put(mut ms MemStore, st &LinStack, key string, head i64) {
	if ms.lin_cold == unsafe { nil } || voidptr(ms.lin_cold) != voidptr(st) {
		return
	}
	if ms.lin_memo == unsafe { nil } || voidptr(ms.lin_memo.st) != voidptr(st)
		|| ms.lin_memo.heads.len >= cold_memo_cap {
		ms.lin_memo = &LinMemo{
			st: unsafe { st }
		}
	}
	ms.lin_memo.heads[key] = head
}

// store_adv_heads answers every stream's head (materialized with a cold tier).
fn store_adv_heads(ms &MemStore) map[string]i64 {
	if ms.lin_cold == unsafe { nil } {
		return ms.adv_pos
	}
	mut out := ms.lin_cold.heads()
	for k, v in ms.adv_pos {
		out[k] = v
	}
	return out
}

// ── seal ───────────────────────────────────────────────────────────────────

// store_lin_prefix answers the name prefix of a store's lineage segments: its
// sidecar's name and a dash — `.cxstore-lineage-` under a directory root,
// `<file>.cxstore-lineage-` beside a file-rooted columnar table, so two tables
// in one directory never share (or sweep) each other's segments.
fn store_lin_prefix(ms &MemStore) string {
	return os.base(ms.lineage_path) + '-'
}

// lin_write_segment lands one image under a fresh generation in `dir`, synced
// plain when `flush`: the sidecar that names it is written after it and
// flushed `full` (store_lineage_seal), which drains it on macOS
// (cx-platform-store#32).
fn lin_write_segment(mut ms MemStore, dir string, img []u8, flush bool) ?(string, string) {
	crc := '${u32(cold_u32(img, img.len - 4)):08x}'
	ms.lin_gen++
	name := store_lin_prefix(ms) + '${ms.lin_gen:08}'
	path := os.join_path(dir, name)
	tmp := path + '.tmp.${os.getpid()}'
	store_write_bytes_image(tmp, img, flush) or {
		os.rm(tmp) or {}
		return none
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return none
	}
	return name, crc
}

// lin_merge_segment writes the merge of the adjacent segments `cs` (oldest
// first; a pair or a group, lin_merge_group_to) to the next
// segment file as lin_write_segment writes an image, streamed through a
// ColdSpill (cx-platform-store#26, as #17's background merge): the seal holds
// a chunk of the merged segment, not the whole of it.
fn lin_merge_segment(mut ms MemStore, dir string, cs []&LinCold, flush bool) ?(string, string) {
	ms.lin_gen++
	name := store_lin_prefix(ms) + '${ms.lin_gen:08}'
	path := os.join_path(dir, name)
	tmp := path + '.tmp.${os.getpid()}'
	mut sp := cold_spill_open(tmp, cold_spill_chunk) or { return none }
	lin_merge_group_to(cs, mut sp) or {
		sp.abort()
		os.rm(tmp) or {}
		return none
	}
	sp.land_at(flush) or {
		os.rm(tmp) or {}
		return none
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return none
	}
	return name, sp.sum
}

// store_lineage_seg_records — a sealed sidecar's segment records: `G` for
// each earlier segment, then the `C` seal naming the newest and the refs
// stack whose top CRC is `refs_crc`
fn store_lineage_seg_records(names []string, sums []string, refs_crc string) string {
	mut sb := []string{}
	for i in 0 .. names.len - 1 {
		sb << 'G\t${names[i]}\t${sums[i]}\n'
	}
	sb << 'C\t${names[names.len - 1]}\t${sums[sums.len - 1]}\t${refs_crc}\n'
	return sb.join('')
}

// store_lineage_seal_records — the segment records of the store's current
// seal (cx-private#2033: a sealed lineage's compaction rewrites the sidecar
// with them, so it stays sealed)
fn store_lineage_seal_records(ms &MemStore) string {
	return store_lineage_seg_records(ms.lin_cold.names, ms.lin_cold.sums, ms.refs_crc)
}

// store_lineage_seal seals the local sidecar at the refs stack whose top
// CRC is `refs_crc`: the acts since the last seal become a new segment
// (merged with the one below it while that is no more than twice its size),
// and the sidecar restarts as header + epoch + floors + `G` records naming
// the earlier segments + the `C` record naming the newest and the refs
// stack. Crash order: the images land first, then the sidecar is replaced
// whole (temp + rename); a kill before the replace leaves the old sidecar
// and its segments, which a boot checks as before. Best-effort like every
// sidecar write: a failure leaves the lineage as it was (the boot then
// verifies it against the refs, the slow path, and reseeds on a mismatch).
// `flush` false (a columnar seal at durability `none`, store.md §10.1,
// cx-platform-store#47) writes the segments and the sidecar with no device
// flush. Caller holds the op lock.
fn store_lineage_seal(mut ms MemStore, refs_crc string, flush bool) {
	mut crc := refs_crc
	if crc == '' && ms.ckpt_job != unsafe { nil } {
		// P26X (2b): the stack's top is a raw level (its CRC is the job's
		// encode): the sidecar names it once the job is adopted
		store_ckpt_join(mut ms)
		crc = ms.refs_crc
	}
	p := store_lineage_seal_prep(mut ms, flush)
	if p.ok {
		store_lineage_seal_publish(mut ms, p, crc, flush)
	}
}

// LinSealPrep — a seal's segments, written and not yet named
// (cx-platform-store#26): the segment stack the sidecar will name and the
// segments this seal opened
struct LinSealPrep {
	ok    bool
	dir   string
	segs  []&LinCold
	names []string
	sums  []string
	fresh []&LinCold
	// the files this prep wrote (a dropped prep removes them)
	wrote []string
	// a group is due for the worker: the publish starts its job
	// (cx-platform-store#26, store_lineage_merge_bg.v)
	bg bool
}

// store_lineage_seal_prep — a seal's first step: the acts since the last seal
// become a new segment and the top segments merge, each written to its own
// file. Nothing names them yet: the sidecar, the store's sealed stack and its
// staged acts are as they were, so the step reads and writes only the
// lineage, and a columnar commit runs it beside its part and refs work
// (store_columnar_commit). Caller holds the op lock.
fn store_lineage_seal_prep(mut ms MemStore, flush bool) LinSealPrep {
	return store_lineage_seal_prep_bg(mut ms, flush, false)
}

// store_lineage_seal_prep_bg — store_lineage_seal_prep for a seal that may
// leave its merges to a worker (`bg`, a put-docs commit on a local columnar
// table; cx-platform-store#26, store_lineage_merge_bg.v): a finished job's
// segment is taken, a group due for the worker is left for the job the
// publish starts, and nothing merges while a job is in flight. With `bg`
// false a job in flight is waited for and the seal merges as before.
fn store_lineage_seal_prep_bg(mut ms MemStore, flush bool, bg bool) LinSealPrep {
	if !ms.lineage_active || ms.lineage_path == '' || ms.read_only || store_lineage_is_bucket(ms) {
		return LinSealPrep{}
	}
	dir := os.dir(ms.lineage_path)
	mut segs := []&LinCold{}
	mut names := []string{}
	mut sums := []string{}
	if ms.lin_cold != unsafe { nil } {
		segs = ms.lin_cold.segs.clone()
		names = ms.lin_cold.names.clone()
		sums = ms.lin_cold.sums.clone()
	}
	// #784 S2b: a segment a failed background job left only in memory gets
	// its file before a sidecar names it
	for i, sg in segs {
		if sg.raw != unsafe { nil } {
			img := lin_raw_encode(sg.raw)
			ckpt_land(os.join_path(dir, names[i]), img) or { return LinSealPrep{} }
			mut c := lin_cold_mem(img, names[i]) or { return LinSealPrep{} }
			segs[i] = c
			sums[i] = ckpt_sum(img)
			continue
		}
		if sg.im.mem {
			ckpt_land(os.join_path(dir, names[i]), sg.im.data) or { return LinSealPrep{} }
		}
	}
	mut fresh := []&LinCold{}
	mut wrote := []string{}
	taken := store_lineage_merge_take(mut ms, mut segs, mut names, mut sums, flush, !bg)
	if taken.merged != unsafe { nil } {
		fresh << taken.merged
		wrote << taken.name
	}
	tail := ms.advances
	if tail.len > 0 || segs.len == 0 {
		// cx-platform-store#99: a bulk session's seals fill one held image
		// (one seal prepares at a time; the image is written here and read
		// back from its file)
		mut img := []u8{}
		if ms.bulk_gc_term != 0 {
			lin_encode_into(mut ms.lin_enc, LinActs{ tail: tail }, ms.adv_pos)
			img = unsafe { ms.lin_enc.img }
		} else {
			img = lin_encode(LinActs{ tail: tail }, ms.adv_pos)
		}
		name, crc := lin_write_segment(mut ms, dir, img, flush) or { return LinSealPrep{} }
		wrote << name
		c := lin_cold_open(os.join_path(dir, name), crc) or { return LinSealPrep{} }
		fresh << c
		segs << c
		names << name
		sums << crc
	}
	// cx-platform-store#16: a merge holds both segments' acts and heads and
	// the merged image at once — capped, so a seal costs O(cap), not O(the
	// store's whole lineage).
	// cx-platform-store#26: the top segments merge in groups (the refs levels'
	// policy, lin_seal_merge_group) in one pass each, so an act is copied about
	// three times on its way to the cap where pairs copied it once per doubling;
	// a pair holding a segment written before CXLIN003 merges as a pair.
	cap := store_cold_cap(ms)
	mut spawn_bg := false
	for {
		if taken.pending {
			// the job's segments stay as they are until it is taken
			break
		}
		mut k := lin_seal_merge_group(segs.map(it.nacts), cap)
		if bg && store_lineage_merge_bg_due(ms, segs, k) {
			spawn_bg = true
			break
		}
		if k < 2 {
			n := segs.len
			if n >= 2 && (!segs[n - 2].v3 || !segs[n - 1].v3)
				&& segs[n - 2].nacts <= 2 * segs[n - 1].nacts
				&& segs[n - 2].nacts + segs[n - 1].nacts <= cap {
				k = 2
			} else {
				break
			}
		}
		mname, mcrc := lin_merge_segment(mut ms, dir, segs[segs.len - k..], flush) or { break }
		wrote << mname
		mc := lin_cold_open(os.join_path(dir, mname), mcrc) or { break }
		fresh << mc
		segs = segs[..segs.len - k].clone()
		names = names[..names.len - k].clone()
		sums = sums[..sums.len - k].clone()
		segs << mc
		names << mname
		sums << mcrc
	}
	return LinSealPrep{
		ok:    true
		dir:   dir
		segs:  segs
		names: names
		sums:  sums
		fresh: fresh
		wrote: wrote
		bg:    spawn_bg
	}
}

// store_lineage_seal_drop lets a prepared seal go unpublished: its segments
// close and the files it wrote go (no sidecar names them)
fn store_lineage_seal_drop(mut ms MemStore, p LinSealPrep) {
	mut fresh := p.fresh.clone()
	for mut f in fresh {
		f.close()
	}
	for name in p.wrote {
		os.rm(os.join_path(p.dir, name)) or {}
	}
}

// store_lineage_seal_publish — a seal's second step, its commit point: the
// sidecar is replaced whole, naming the prepared segments and the refs stack
// whose top CRC is `refs_crc`; the staged acts are then the newest segment's
fn store_lineage_seal_publish(mut ms MemStore, p LinSealPrep, refs_crc string, flush bool) {
	// cx-private#2037 P24X: a leader's log append written after its lock is published first
	store_leadio_settle(mut ms)
	dir := p.dir
	segs := p.segs
	names := p.names
	sums := p.sums
	mut fresh := p.fresh.clone()
	mut sb := []string{}
	sb << '${store_lineage_header}\n'
	sb << store_lineage_epoch_record(ms.feed_boot)
	mut fkeys := ms.adv_floor.keys()
	fkeys.sort()
	for k in fkeys {
		fl := ms.adv_floor[k] or { continue }
		sb << store_lineage_floor_record(k, fl, store_adv_head(ms, k))
	}
	sb << store_lineage_seg_records(names, sums, refs_crc)
	// cx-platform-store#25: the segment holds every act the active log holds
	mark, mgen, mn := store_lineage_log_mark(ms)
	sb << mark
	stmp := ms.lineage_path + '.tmp.${os.getpid()}'
	mut moved := true
	store_write_file_at(stmp, sb.join(''), if flush { cxstore.Durability.full } else { .nosync }) or {
		moved = false
	}
	if moved {
		os.mv(stmp, ms.lineage_path) or { moved = false }
		cxstore.held_replaced()
	}
	if moved {
		// #784 S2a: the staged acts are in the new segment (tail = advances)
		ms.lineage_pend = []
		ms.lin_defer_from = -1
		store_lineage_log_marked(mut ms, mgen, mn)
	}
	if !moved {
		os.rm(stmp) or {}
		// the next publish lists the directory again
		ms.lin_listed = false
		for mut f in fresh {
			f.close()
		}
		return
	}
	// the files this publish stops naming, by name: the segments of the stack
	// it replaces and the files the seal wrote (a merge's inputs)
	mut unnamed := []string{}
	if ms.lin_cold != unsafe { nil } {
		for n in ms.lin_cold.names {
			if n !in names {
				unnamed << n
			}
		}
	}
	for n in p.wrote {
		if n !in names && n !in unnamed {
			unnamed << n
		}
	}
	// P7X-FIX: no free reader between the segments' close and the swap
	cold_retire_begin()
	if ms.lin_cold != unsafe { nil } {
		for mut old in ms.lin_cold.segs {
			if !lin_holds(segs, old) {
				sfilt_job_release(ms.lin_cold.sfilt, voidptr(old))
				old.close()
			}
		}
	}
	for mut f in fresh {
		if !lin_holds(segs, f) {
			f.close()
		}
	}
	nl := lin_stack_of(segs, names, sums)
	store_sfilt_adopt_lin(mut ms, nl)
	ms.lin_cold = nl
	cold_retire_end()
	ms.advances = []
	ms.adv_pos = map[string]i64{}
	// cx-platform-store#26: the files the sidecar no longer names go on a
	// worker — a merged-away segment grows with the store, and its unlink was
	// the committing thread's (the one before is joined first: one at a time)
	store_lineage_sweep_join(mut ms)
	lin_prefix := store_lin_prefix(ms)
	mut gone := []string{}
	if !ms.lin_listed {
		// the first publish after an open, or after one that failed: the
		// directory is listed for what a kill or the failure left
		ms.lin_listed = true
		ms.lin_lists++
		for e in os.ls(dir) or { []string{} } {
			if e.starts_with(lin_prefix) && e !in names && !store_lineage_merge_owns(ms, e) {
				gone << os.join_path(dir, e)
			}
		}
	} else {
		// after it a publish removes by name (the listing grew with the
		// segment count and was the committing thread's at every commit)
		for e in unnamed {
			if e.starts_with(lin_prefix) && !store_lineage_merge_owns(ms, e) {
				gone << os.join_path(dir, e)
			}
		}
	}
	store_lineage_sweep(mut ms, gone)
	if p.bg {
		store_lineage_merge_spawn(mut ms, flush)
	}
}

// store_lineage_sweep hands segment files nothing names any more to a worker
// (caller holds the op-lock and has joined the sweep before): the list is
// fixed here, so a file a later seal writes is never on it. A kill before the
// worker ends leaves files the next publish lists again.
fn store_lineage_sweep(mut ms MemStore, paths []string) {
	if paths.len == 0 {
		return
	}
	ms.lin_sweep_paths = paths
	ms.lin_sweeps++
	store_put_alloc_bg_start()
	ms.lin_sweep_th = spawn store_lineage_sweep_run_w(paths)
	ms.lin_sweep_on = true
}

fn store_lineage_sweep_run(paths []string) {
	for p in paths {
		os.rm(p) or {}
	}
}

// store_lineage_sweep_join waits for the sweep in flight: the next publish, a
// close, a reader of the directory.
fn store_lineage_sweep_join(mut ms MemStore) {
	if ms.lin_sweep_on {
		ms.lin_sweep_th.wait()
		ms.lin_sweep_on = false
	}
}

// store_lineage_delta_matches is the sealed boot's fold check: the acts
// since the seal (`acts`) against the refs changed since the checkpoint the
// seal names (store_refs.v's hot tier). Every entity an act touched must be
// in the state its last act left it, and every change the hot tier holds
// must have an act — in both directions, as the whole-history check is.
fn store_lineage_delta_matches(ms &MemStore, acts []StoreAdvance) bool {
	mut doc_kind := map[string]string{}
	mut doc_root := map[string][]u8{}
	mut ref_root := map[string][]u8{}
	mut alias_kind := map[string]string{}
	mut alias_val := map[string]string{}
	for a in acts {
		match a.plane {
			'docs' {
				doc_kind[a.hash] = a.kind
				doc_root[a.hash] = a.root
			}
			'refs' {
				ref_root[a.name] = a.root
			}
			'aliases' {
				alias_kind[a.name] = a.kind
				alias_val[a.name] = a.hash
			}
			else {
				return false
			}
		}
	}
	for h, k in doc_kind {
		match k {
			'insert' {
				r := store_act_root(ms, h) or { return false }
				if r != (doc_root[h] or { return false }) {
					return false
				}
			}
			'retract' {
				if store_doc_live(ms, h) {
					return false
				}
			}
			'erase' {
				if h !in ms.erased || store_doc_live(ms, h) {
					return false
				}
			}
			else {
				return false
			}
		}
	}
	for name, r in ref_root {
		rr := store_root(ms, name) or { return false }
		if rr != r {
			return false
		}
	}
	for name, k in alias_kind {
		if k == 'retract' {
			if store_has_alias(ms, name) {
				return false
			}
		} else if (store_alias(ms, name) or { return false }) != (alias_val[name] or { '' }) {
			return false
		}
	}
	for h, _ in ms.obj_roots {
		if h !in doc_kind && h !in ref_root {
			return false
		}
	}
	for h in ms.doc_order { // a docs-map store's hot docs (a local columnar table)
		if h !in doc_kind && h !in ref_root {
			return false
		}
	}
	for h, _ in ms.cold_dead {
		if h !in doc_kind {
			return false
		}
	}
	// cx-private#2059: a replication group's own aliases (cx-group/) are off
	// the lineage (store_feed_append records no act for them), so none of
	// them is asked for one — asking refused every daemon store's sealed
	// lineage and reseeded it from the whole store at each open
	for a, _ in ms.aliases {
		if a !in alias_kind && !a.starts_with(grp_local_alias_prefix) {
			return false
		}
	}
	for a, _ in ms.cold_alias_dead {
		if a !in alias_kind && !a.starts_with(grp_local_alias_prefix) {
			return false
		}
	}
	return true
}

// store_lineage_sweep_run_w — the sweep on its worker; its bytes are the
// lineage's (cx-platform-store#99)
fn store_lineage_sweep_run_w(paths []string) {
	m0 := gc_thread_allocated()
	store_lineage_sweep_run(paths)
	store_put_alloc_add(put_alloc_lineage, gc_thread_allocated() - m0)
	store_put_alloc_bg_done()
}
