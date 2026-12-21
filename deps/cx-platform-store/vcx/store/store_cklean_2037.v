@[has_globals]
module store

import os
import sync.stdatomic

// store_cklean_2037.v — cx-private#2037 P23X (CX_2037_CKLEAN, pp2037-p23xa): the
// allocation census of a refs checkpoint, by phase. W1 1 writer's peak footprint
// follows the collector's free pool, and the pool jumps at each checkpoint
// (VGC_GCTRACE=1 spans 392 -> 666 in one collection cycle, 4-5 MB allocated in the
// burst; box-2 STREAMS/state/measure/dp2037p/hr1.log). These counters say which
// phase of a checkpoint allocated it, always on: the bytes of collected memory
// each phase allocated (gc_thread_allocated of the thread that ran it), summed
// over every checkpoint since the process started (monotone; a reader takes a
// baseline and subtracts). Under a collector other than vgc they are not a census.
//
//   freeze-level    the hot tier encoded as one level image (store_ckpt_begin)
//   freeze-lineage  the lineage tail encoded as a segment, the sidecar head
//   freeze-adopt    the rest of the freeze: the stack's lists, the erased copy,
//                   the stack adopted (filters, column stand), the job
//   work-land       the worker: the in-memory images written and mapped
//   work-full       the worker: a full rebase's base images (encode_stack)
//   work-merge      the worker: level merges (streamed)
//   work-manifest   the worker: the manifest header temp
//   work-lineage    the worker: the lineage segments, merges and sidecar temp
//   adopt-refs      the adoption under the lock: renames, the stack swapped
//   adopt-lineage   the adoption of the lineage half
//   sync            a synchronous checkpoint (store_cxpack_checkpoint_mode), whole
const ck_freeze_level = 0
const ck_freeze_lineage = 1
const ck_freeze_adopt = 2
const ck_work_land = 3
const ck_work_full = 4
const ck_work_merge = 5
const ck_work_manifest = 6
const ck_work_lineage = 7
const ck_adopt_refs = 8
const ck_adopt_lineage = 9
const ck_sync = 10
const ck_phases = 11

fn ck_name(ph int) string {
	return match ph {
		ck_freeze_level { 'freeze-level' }
		ck_freeze_lineage { 'freeze-lineage' }
		ck_freeze_adopt { 'freeze-adopt' }
		ck_work_land { 'work-land' }
		ck_work_full { 'work-full' }
		ck_work_merge { 'work-merge' }
		ck_work_manifest { 'work-manifest' }
		ck_work_lineage { 'work-lineage' }
		ck_adopt_refs { 'adopt-refs' }
		ck_adopt_lineage { 'adopt-lineage' }
		else { 'sync' }
	}
}

__global (
	store_ck_alloc [11]u64
	// background jobs adopted, of them full rebases; synchronous checkpoints
	store_ck_jobs  u64
	store_ck_fulls u64
	store_ck_syncs u64
	// the most one checkpoint (freeze + work + adopt, or a synchronous one)
	// allocated, and the bytes and phase of its largest phase
	store_ck_max       u64
	store_ck_max_full  u64
	store_ck_max_phase int
	store_ck_max_pb    u64
	// the most one checkpoint allocated in each phase
	store_ck_max_by [11]u64
)

// store_ck_add charges n bytes to phase ph (any thread)
@[inline]
fn store_ck_add(ph int, n u64) {
	mut r := n
	for r > u64(max_i32) {
		stdatomic.add_u64(&store_ck_alloc[ph], max_i32)
		r -= u64(max_i32)
	}
	stdatomic.add_u64(&store_ck_alloc[ph], int(r))
}

// store_ck_snapshot — every phase's count now
fn store_ck_snapshot() []u64 {
	mut out := []u64{len: ck_phases}
	for i in 0 .. ck_phases {
		out[i] = stdatomic.load_u64(&store_ck_alloc[i])
	}
	return out
}

// CkMeter — one checkpoint's bytes by phase, charged on the thread running it
struct CkMeter {
mut:
	mark u64
	by   [11]u64
}

fn ck_meter() CkMeter {
	return CkMeter{
		mark: gc_thread_allocated()
	}
}

// to charges the bytes since the last mark to phase ph and re-marks (the
// thread that made the meter's mark, or a mark it took with restart)
fn (mut m CkMeter) to(ph int) {
	now := gc_thread_allocated()
	d := now - m.mark
	m.by[ph] += d
	store_ck_add(ph, d)
	m.mark = gc_thread_allocated()
}

fn (mut m CkMeter) restart() {
	m.mark = gc_thread_allocated()
}

// store_ck_done records one finished checkpoint's bytes (the adopting thread)
fn store_ck_done(m &CkMeter, full bool, sync bool) {
	mut tot := u64(0)
	mut top := 0
	for i in 0 .. ck_phases {
		tot += m.by[i]
		if m.by[i] > m.by[top] {
			top = i
		}
		if m.by[i] > store_ck_max_by[i] {
			store_ck_max_by[i] = m.by[i]
		}
	}
	if sync {
		stdatomic.add_u64(&store_ck_syncs, 1)
	} else {
		stdatomic.add_u64(&store_ck_jobs, 1)
		if full {
			stdatomic.add_u64(&store_ck_fulls, 1)
		}
	}
	if full {
		if tot > store_ck_max_full {
			store_ck_max_full = tot
		}
	}
	if tot > store_ck_max {
		store_ck_max = tot
		store_ck_max_phase = top
		store_ck_max_pb = m.by[top]
	}
}

fn store_ck_reset_max() {
	store_ck_max = 0
	store_ck_max_full = 0
	store_ck_max_phase = 0
	store_ck_max_pb = 0
	for i in 0 .. ck_phases {
		store_ck_max_by[i] = 0
	}
}

// ── the switch: CX_2037_CKLEAN ───────────────────────────────────────────────
// Step 1's read (W1 shape, 2,400 appends, W1LEAN on): 9 checkpoints, 6 of them
// full rebases, 4.0 MB allocated a checkpoint on average, 9.6 MB at most; the top
// phase is work-full (2.3 MB a full, growing with the live refs): the rebase's
// encode built every live key as a string, each doc and alias as a record, the
// sorted indexes from them, and the whole base image in memory
// (store_cxpack_refs_encode_stack). On, a background full rebase whose levels
// are all CXREFS05 and whose live refs fit one image folds the stack instead:
// the two top levels merge by bytes (cold_merge_join_to, as the worker's level
// merges do), streamed to their file through a ckpt_cklean_chunk buffer, until
// one level — the base — is left. The base is the rebase's image byte for byte
// (CX_2037_CKLEAN_VERIFY=1 compares every fold with today's encode). Off (the
// default), today's encode.

// the bytes a fold's streamed image keeps in memory before whole blocks go to
// its file
const ckpt_cklean_chunk = 16 * 1024

__global (
	g_cklean u64 // 0 = not read yet, 1 = on, 2 = off
	// CX_2037_CKLEAN_VERIFY=1: folds compared with today's encode, and those that
	// differed
	store_ck_verify_n   u64
	store_ck_verify_bad u64
)

// cklean_on — CX_2037_CKLEAN (default on, the landing default; =0 off), read once.
fn cklean_on() bool {
	mut s := stdatomic.load_u64(&g_cklean)
	if s == 0 {
		s = if os.getenv('CX_2037_CKLEAN') != '0' { u64(1) } else { u64(2) }
		stdatomic.store_u64(&g_cklean, s)
	}
	return s == 1
}

// cklean_set sets the switch (tests); answers the old setting.
fn cklean_set(on bool) bool {
	old := cklean_on()
	stdatomic.store_u64(&g_cklean, if on { u64(1) } else { u64(2) })
	return old
}

// ckpt_fold_ok — the job's full rebase may fold its stack: the switch on, two
// levels or more, every one CXREFS05, the live refs inside one image (past the
// cap the rebase writes chunks, cx-private#2036) and the merges inside the job's
// generations
fn ckpt_fold_ok(levels []&ColdRefs, cap int, gen int, gen_end int) bool {
	if !cklean_on() || levels.len < 2 || gen + levels.len - 1 > gen_end {
		return false
	}
	for l in levels {
		if !l.v5 {
			return false
		}
	}
	top := levels[levels.len - 1]
	return cap <= 0 || top.live_d + top.live_a <= cap
}

// ckpt_fold_verify (CX_2037_CKLEAN_VERIFY=1, tests) — today's encode of the
// stack the fold started from, compared byte for byte with the base it wrote
fn ckpt_fold_verify(levels []&ColdRefs, names []string, sums []string, erased [][]string, cap int, path string) {
	imgs := store_cxpack_refs_encode_stack(cold_stack_of(levels, names, sums), erased, cap)
	got := os.read_bytes(path) or { []u8{} }
	stdatomic.add_u64(&store_ck_verify_n, 1)
	if imgs.len != 1 || imgs[0] != got {
		stdatomic.add_u64(&store_ck_verify_bad, 1)
		eprintln('ckpt_fold_verify: ${os.base(path)} differs from the rebase encode (${imgs.len} images, ${if imgs.len > 0 {
			imgs[0].len
		} else {
			0
		}} B vs ${got.len} B)')
	}
}


// ckpt_merge_chunk — the chunk a background job's level and lineage merges
// stream through: ckpt_cklean_chunk with the switch on (each merge held a
// 1 MiB buffer: most of a W1 checkpoint's lineage half), else today's
fn ckpt_merge_chunk() int {
	return if cklean_on() { ckpt_cklean_chunk } else { cold_spill_chunk }
}

// store_active_refs_gen_n / store_active_lin_gen_n — the active log's
// generation and record count for a checkpoint's freeze, adoption and
// lineage mark: with the switch on without the joined text the callers
// dropped (active_refs_gen_n), else today's active_*_state
fn store_active_refs_gen_n(ms &MemStore) (u64, int) {
	if cklean_on() {
		return ms.obj_pack.active_refs_gen_n()
	}
	_, g, n := ms.obj_pack.active_refs_state()
	return g, n
}

fn store_active_lin_gen_n(ms &MemStore) (u64, int) {
	if cklean_on() {
		return ms.obj_pack.active_lin_gen_n()
	}
	_, g, n := ms.obj_pack.active_lin_state()
	return g, n
}

// store_ck_encode_level — store_cxpack_refs_encode_level's image (byte for
// byte; CX_2037_CKLEAN_VERIFY=1 compares) through the store's held lists: the
// docs and aliases lists and the encoder's offset, sort and hash lists are
// kept from one freeze to the next (their keys let go after each), and the
// order sets are built only when the hot tier holds an override (a key of the
// maps that its order list does not hold) — W1's hot tier holds none
fn store_ck_encode_level(mut ms MemStore) []u8 {
	mut docs := unsafe { ms.ck_docs }
	if docs.cap < ms.obj_roots.len {
		docs = []ColdDoc{cap: ms.obj_roots.len}
	} else {
		unsafe { docs.grow_len(-docs.len) }
	}
	for k in ms.doc_order {
		root := ms.obj_roots[k] or { continue }
		docs << ColdDoc{
			key:  k
			root: root
			blob: k in ms.blob_kind
		}
	}
	if docs.len != ms.obj_roots.len {
		mut in_order := map[string]bool{}
		for k in ms.doc_order {
			in_order[k] = true
		}
		for k, root in ms.obj_roots {
			if k !in in_order {
				docs << ColdDoc{
					key:  k
					root: root
					blob: k in ms.blob_kind
					over: true
				}
			}
		}
	}
	mut als := unsafe { ms.ck_als }
	if als.cap < ms.aliases.len {
		als = []ColdAlias{cap: ms.aliases.len}
	} else {
		unsafe { als.grow_len(-als.len) }
	}
	for a in ms.alias_order {
		v := ms.aliases[a] or { continue }
		als << ColdAlias{
			name:  a
			value: v
		}
	}
	if als.len != ms.aliases.len {
		mut a_order := map[string]bool{}
		for a in ms.alias_order {
			a_order[a] = true
		}
		for a, v in ms.aliases {
			if a !in a_order {
				als << ColdAlias{
					name:  a
					value: v
					over:  true
				}
			}
		}
	}
	mut erased := [][]string{cap: ms.erased_order.len}
	for h in ms.erased_order {
		t := ms.erased[h] or { continue }
		erased << [h, t]
	}
	// the image is the level's own: a new buffer each time
	ms.ck_eb.b = []u8{}
	cold_refs_encode_level_into(mut ms.ck_eb, docs, als, erased, ms.cold_dead.keys(),
		ms.cold_alias_dead.keys(), store_root_count(ms), store_alias_count(ms))
	img := ms.ck_eb.b
	ms.ck_eb.b = []u8{}
	ms.ck_eb = store_ck_eb_keep(ms.ck_eb)
	if os.getenv('CX_2037_CKLEAN_VERIFY') == '1' {
		// today's encode: the switch off for it (the level's lists and sizing)
		old := cklean_set(false)
		want := store_cxpack_refs_encode_level(ms)
		cklean_set(old)
		stdatomic.add_u64(&store_ck_verify_n, 1)
		if want != img {
			stdatomic.add_u64(&store_ck_verify_bad, 1)
			eprintln('store_ck_encode_level: the freeze level differs from today\'s encode (${want.len} B vs ${img.len} B)')
		}
	}
	// the held lists let their keys go
	for i in 0 .. docs.len {
		docs[i] = ColdDoc{}
	}
	for i in 0 .. als.len {
		als[i] = ColdAlias{}
	}
	store_ck_keep_lists(mut ms, docs, als)
	return img
}

// ck_keep_bytes — the most a store keeps of each held list (docs, aliases)
// between freezes: a W1 freeze's lists (a few docs) are kept and reused; a
// bulk freeze's are let go. https://github.com/cx-home/cx-platform-store/issues/151
// P14 L4: a journal run seal's commit puts a list blob, a list alias and a
// head move a sealed stream — 25,404 docs + 16,936 aliases at 20,000 streams,
// ~4-5 MB of lists the store held to its close (P6 gate 6 (b))
const ck_keep_bytes = 256 * 1024

// store_ck_eb_keep — the refs encoder's scratch a store keeps for its next
// freeze (https://github.com/cx-home/cx-platform-store/issues/151 P14 L6):
// kept whole while all its lists together are within ck_keep_bytes (its sort
// keys let their key strings go), else let go — a journal run seal's bulk
// freeze left 3.9 MB of offset / sort / hash / value lists held to the
// store's close
fn store_ck_eb_keep(eb ColdEncBuf) ColdEncBuf {
	n := eb.b.cap + (eb.doc_off.cap + eb.al_off.cap) * 8 +
		(eb.didx.cap + eb.aidx.cap + eb.sort_tmp.cap) * int(sizeof(ColdSortKey)) +
		(eb.dh.cap + eb.ah.cap + eb.words.cap + eb.dvals.cap + eb.avals.cap) * 8
	if n > ck_keep_bytes {
		return ColdEncBuf{}
	}
	mut k := eb
	ck_sort_clear(mut k.didx)
	ck_sort_clear(mut k.aidx)
	ck_sort_clear(mut k.sort_tmp)
	return k
}

// store_ck_lin_keep — the lineage encoder's scratch, kept as store_ck_eb_keep
// keeps the refs one (1.05 MB of offset / hash lists after a 20 k-stream seal)
fn store_ck_lin_keep(sc LinEncScratch) LinEncScratch {
	n := sc.img.cap + (sc.act_off.cap + sc.head_off.cap + sc.kh.cap) * 8
	if n > ck_keep_bytes {
		return LinEncScratch{}
	}
	return sc
}

// ck_sort_clear — a kept sort list lets its keys go (the collector scans the
// whole block, past len)
fn ck_sort_clear(mut a []ColdSortKey) {
	unsafe { a.grow_len(a.cap - a.len) }
	for i in 0 .. a.len {
		a[i] = ColdSortKey{}
	}
	unsafe { a.grow_len(-a.len) }
}

// store_ck_keep_lists — hands the freeze's lists back to the store when they
// are within ck_keep_bytes each, else empty ones (the next bulk freeze sizes
// its own)
fn store_ck_keep_lists(mut ms MemStore, docs []ColdDoc, als []ColdAlias) {
	ms.ck_docs = if docs.cap * int(sizeof(ColdDoc)) > ck_keep_bytes { []ColdDoc{} } else { docs }
	ms.ck_als = if als.cap * int(sizeof(ColdAlias)) > ck_keep_bytes { []ColdAlias{} } else { als }
}

// store_ck_lin_encode — lin_encode of the freeze's lineage tail through the
// store's held offset lists, its image (new each time: the segment's own)
// sized to an upper bound of its bytes rather than the estimate and its
// quarter of slack (~50 % over a W1 tail's image)
fn store_ck_lin_encode(mut ms MemStore, tail []StoreAdvance) []u8 {
	want := lin_ck_want(tail, ms.adv_pos)
	ms.ck_lin.img = []u8{}
	ms.ck_lin.want = want
	lin_encode_into(mut ms.ck_lin, LinActs{ tail: tail }, ms.adv_pos)
	img := ms.ck_lin.img
	ms.ck_lin.img = []u8{}
	ms.ck_lin.want = 0
	ms.ck_lin = store_ck_lin_keep(ms.ck_lin)
	if os.getenv('CX_2037_CKLEAN_VERIFY') == '1' {
		ref := lin_encode(LinActs{ tail: tail }, ms.adv_pos)
		stdatomic.add_u64(&store_ck_verify_n, 1)
		if ref != img {
			stdatomic.add_u64(&store_ck_verify_bad, 1)
			eprintln('store_ck_lin_encode: the freeze segment differs from lin_encode (${ref.len} B vs ${img.len} B)')
		}
	}
	return img
}

// lin_head_of — store_ck_lin_head's bytes written by the checkpoint job
// (P26X (2)): the epoch and floors as of the freeze, each floor's head read
// from the frozen segments, newest first (the raw tail's heads, then the
// sealed ones), as store_adv_head read them at the freeze
fn lin_head_of(feed string, floors map[string]i64, segs []&LinCold) string {
	mut fkeys := floors.keys()
	fkeys.sort()
	mut want := store_lineage_header.len + feed.len + 16
	for k in fkeys {
		want += 2 * k.len + 3 * 20 + 6
	}
	mut b := []u8{cap: want + 1}
	lin_put_str(mut b, store_lineage_header)
	b << `\n`
	b << `E`
	b << `\t`
	lin_put_str(mut b, feed)
	b << `\t`
	b << `0`
	b << `\n`
	for k in fkeys {
		fl := floors[k] or { continue }
		mut h := i64(0)
		for i := segs.len - 1; i >= 0; i-- {
			h = segs[i].head(k)
			if h > 0 {
				break
			}
		}
		b << `F`
		b << `\t`
		lin_put_i64(mut b, k.len)
		b << `\t`
		lin_put_i64(mut b, fl)
		b << `\t`
		lin_put_i64(mut b, h)
		b << `\n`
		lin_put_str(mut b, k)
		b << `\n`
	}
	return b.bytestr()
}

// lin_ck_want — an upper bound of a tail segment's image bytes
fn lin_ck_want(tail []StoreAdvance, pos map[string]i64) int {
	mut want := lin_cold_head4 + 64
	// an act record: plane, kind, pos, ppos, root (u8 length), name (u32
	// length), the hash (a u32 tag and its digest, else a u32 length and its
	// text), and its u64 offset in the index
	for a in tail {
		want += 27 + a.root.len + a.name.len + (if ck_is_addr(a.hash) { 32 } else { a.hash.len }) + 8
	}
	for k, _ in pos {
		want += 2 * k.len + 48
	}
	want += (pos.len * cold_filter_bits_per_key / 512 + 2) * 64
	want += (want / cold_block + 2) * 4 + 64
	return want
}

// store_ck_lin_head — the sidecar's header, epoch and floor records (the text
// the freeze joined from a string a stream) written into one buffer sized to
// an upper bound of its bytes; the answer is a view of it, not a copy
fn store_ck_lin_head(ms &MemStore) string {
	mut fkeys := ms.adv_floor.keys()
	fkeys.sort()
	mut want := store_lineage_header.len + ms.feed_boot.len + 16
	for k in fkeys {
		want += 2 * k.len + 3 * 20 + 6
	}
	mut b := []u8{cap: want + 1}
	lin_put_str(mut b, store_lineage_header)
	b << `\n`
	b << `E`
	b << `\t`
	lin_put_str(mut b, ms.feed_boot)
	b << `\t`
	b << `0`
	b << `\n`
	for k in fkeys {
		fl := ms.adv_floor[k] or { continue }
		b << `F`
		b << `\t`
		lin_put_i64(mut b, k.len)
		b << `\t`
		lin_put_i64(mut b, fl)
		b << `\t`
		lin_put_i64(mut b, store_adv_head(ms, k))
		b << `\n`
		lin_put_str(mut b, k)
		b << `\n`
	}
	if os.getenv('CX_2037_CKLEAN_VERIFY') == '1' {
		mut sb := []string{}
		sb << '${store_lineage_header}\n'
		sb << store_lineage_epoch_record(ms.feed_boot)
		for k in fkeys {
			fl := ms.adv_floor[k] or { continue }
			sb << store_lineage_floor_record(k, fl, store_adv_head(ms, k))
		}
		want_s := sb.join('')
		stdatomic.add_u64(&store_ck_verify_n, 1)
		if want_s.bytes() != b {
			stdatomic.add_u64(&store_ck_verify_bad, 1)
			eprintln('store_ck_lin_head: the sidecar head differs from the joined records (${want_s.len} B vs ${b.len} B)')
		}
	}
	return unsafe { tos(b.data, b.len) }
}

// ckpt_side_bytes — the sidecar's bytes (head, the G records, the C record,
// the mark) in one buffer of their exact size, not joined and copied again
fn ckpt_side_bytes(head string, lnames []string, lsums []string, rsum string, mark string) []u8 {
	mut n := head.len + mark.len + 6 + lnames[lnames.len - 1].len + lsums[lsums.len - 1].len + rsum.len
	for i in 0 .. lnames.len - 1 {
		n += 4 + lnames[i].len + lsums[i].len
	}
	mut b := []u8{cap: n}
	lin_put_str(mut b, head)
	for i in 0 .. lnames.len - 1 {
		b << `G`
		b << `\t`
		lin_put_str(mut b, lnames[i])
		b << `\t`
		lin_put_str(mut b, lsums[i])
		b << `\n`
	}
	b << `C`
	b << `\t`
	lin_put_str(mut b, lnames[lnames.len - 1])
	b << `\t`
	lin_put_str(mut b, lsums[lsums.len - 1])
	b << `\t`
	lin_put_str(mut b, rsum)
	b << `\n`
	lin_put_str(mut b, mark)
	return b
}

// kidx_keys_encode_sk is kidx_keys_encode over a sorted index's pairs, the
// values into `out` (a held list, emptied first) — no list of the keys built
fn kidx_keys_encode_sk(keys []ColdSortKey, mut out []u64) ([]string, []int) {
	if out.cap < keys.len {
		out = []u64{cap: keys.len}
	} else {
		unsafe { out.grow_len(-out.len) }
	}
	mut pres := []string{}
	mut starts := []int{}
	mut c := KidxCut{}
	mut s := 0
	for i, k in keys {
		if c.splits(k.key) {
			pre := c.prefix()
			for x in s .. i {
				out << kidx_enc(keys[x].key, pre.len)
			}
			pres << pre
			starts << s
			s = i
			c.reset()
		}
		c.add(k.key)
	}
	if c.n > 0 {
		pre := c.prefix()
		for x in s .. keys.len {
			out << kidx_enc(keys[x].key, pre.len)
		}
		pres << pre
		starts << s
	}
	return pres, starts
}

// ck_is_addr — `s` is an address's text as cxstore.address_digest_at reads
// it ('sha2-256:' and 64 lowercase hex digits): its field is a 32-byte digest
fn ck_is_addr(s string) bool {
	if s.len != 73 || !s.starts_with(kidx_addr_prefix) {
		return false
	}
	for i in 9 .. 73 {
		c := s[i]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}

// cold_k16_bound — the most bytes cold_put_k16_known writes for a key (an
// address's field is its digest; a key the check does not take is counted
// at its text's length, the most it can take)
@[inline]
fn cold_k16_bound(key string, kd []u8) int {
	if kd.len == 32 || ck_is_addr(key) {
		return 34
	}
	return 2 + key.len
}

// cold_level_bound — an upper bound of the bytes cold_refs_encode_level_into
// writes for these lists (records, indexes, filters, prefixes, the seal)
fn cold_level_bound(docs []ColdDoc, aliases []ColdAlias, erased [][]string, dead_docs []string, dead_alias []string, kx bool, dpres []string, apres []string) int {
	mut n := cold_refs_head4 + cold_filter_tag.len + 64
	ix := if kx { 16 } else { 8 }
	for d in docs {
		n += 1 + cold_k16_bound(d.key, d.kd) + d.root.len + ix + 8
	}
	for a in aliases {
		n += 4 + a.name.len + cold_k16_bound(a.value, a.vd) + ix + 8
	}
	for e in erased {
		n += 2 + e[0].len + 4 + e[1].len
	}
	for k in dead_docs {
		n += 2 + k.len + 8
	}
	for k in dead_alias {
		n += 4 + k.len + 8
	}
	n += 2 * 8 + ((docs.len * cold_filter_bits_per_key + 511) / 512) * 64
	n += ((aliases.len * cold_filter_bits_per_key + 511) / 512) * 64
	for p in dpres {
		n += 6 + p.len
	}
	for p in apres {
		n += 6 + p.len
	}
	n += 8
	n += (n / cold_block + 2) * 4 + 16
	return n
}
