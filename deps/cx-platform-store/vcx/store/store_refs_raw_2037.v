module store

// cx-private#2037 P26X (2b) — the freeze's refs level handed to the
// checkpoint job RAW (CX_2037_LEADIO=1; CX_2037_REFSRAW=0 restores the
// encode under the lock). The freeze builds the encoder's own lists — the
// docs in their order then the overrides, the aliases likewise — and the
// record of each key (dpos / apos), and moves the removal sets in; it sorts
// nothing and writes no bytes. Readers reach it as a level of the stack
// through the record methods (store_refs_cold.v: `if c.raw != nil`), so a
// key deleted after the freeze is a removal over a level like any other
// (cold_dead), never a resurrection. The job encodes it into the very image
// the freeze would have (cold_refs_encode_level_into, same lists) and the
// adopt swaps that level in.
import sync
import sync.stdatomic

@[heap]
struct RefsRaw {
mut:
	// P26X (2c): the hot tier MOVED in at the freeze (store_refs_raw_take) —
	// no key walked under the lock; readers in the window find a key here
	roots  map[string][]u8   // obj_roots
	order  []string          // doc_order: the level's new docs, in order
	blobs  map[string]bool   // blob_kind
	avals  map[string]string // aliases
	aorder []string          // alias_order
	ddead  map[string]bool
	adead  map[string]bool
	erased [][]string
	live_d int
	live_a int
	// the store's encode scratch (ms.ck_eb) and its lists (ms.ck_docs /
	// ck_als), lent to the job's encode and given back at the adopt
	// (store_ckpt_scratch_back)
	eb ColdEncBuf
	// the encoder's lists (docs in order then the overrides, aliases
	// likewise), built once off the lock by the job (or a record walk that
	// comes first) over the lent lists: `built` set under mu
	built u64
	docs  []ColdDoc
	als   []ColdAlias
	onew  map[string]bool // order's keys, built only when overrides exist
	anew  map[string]bool
	// the records a find assigns lazily, key by key (raw_lz_base + i)
	lzd  []string
	lzdp map[string]int
	lza  []string
	lzap map[string]int
	// the sorted views, built once by the first reader that asks (a key
	// order walk, a prefix read, a removal by position)
	mu &sync.Mutex = sync.new_mutex()
	sv &RawSorted  = unsafe { nil }
}

// a lazily assigned record (a find's) is raw_lz_base + its index; a record
// below it is a position in the encoder's lists (an order / sorted walk)
const raw_lz_base = 1 << 30
// raw_key_rec — a stack lookup's hit on a raw level that asked no record
const raw_key_rec = -2

@[heap]
struct RawSorted {
mut:
	ds  []int // doc records in key order
	as_ []int // alias records in name order
	dd  []string
	ad  []string
}

// cold_refs_raw — the freeze's level (caller holds the op-lock): counts
// only; the hot tier is moved in by store_refs_raw_take right before the
// adopt empties the hot maps (store_refs_adopt_cold). `erased` as the
// freeze built it.
fn cold_refs_raw(mut ms MemStore, erased [][]string) &ColdRefs {
	mut r := &RefsRaw{
		erased: erased
		live_d: store_root_count(ms)
		live_a: store_alias_count(ms)
		eb:     ms.ck_eb
		docs:   ms.ck_docs
		als:    ms.ck_als
	}
	ms.ck_eb = ColdEncBuf{}
	ms.ck_docs = []ColdDoc{}
	ms.ck_als = []ColdAlias{}
	return &ColdRefs{
		raw:     r
		ndocs:   ms.obj_roots.len
		nalias:  ms.aliases.len
		nerased: erased.len
		ndo:     ms.doc_order.len
		nao:     ms.alias_order.len
		ndd:     ms.cold_dead.len
		nda:     ms.cold_alias_dead.len
		live_d:  r.live_d
		live_a:  r.live_a
		v5:      false // never byte-merged: a merge reads it through its records
	}
}

// store_refs_raw_take — the hot tier into the raw level, moved (the caller
// holds the op-lock; store_refs_adopt_cold gives the store fresh maps next)
fn store_refs_raw_take(mut ms MemStore, lvl &ColdRefs) {
	mut r := lvl.raw
	r.roots = ms.obj_roots.move()
	r.order = ms.doc_order
	ms.doc_order = []
	r.blobs = ms.blob_kind.move()
	r.avals = ms.aliases.move()
	r.aorder = ms.alias_order
	ms.alias_order = []
	r.ddead = ms.cold_dead.move()
	r.adead = ms.cold_alias_dead.move()
}

// lists — the encoder's lists, built once (the job first; any thread, hence
// the lock)
fn (r &RefsRaw) lists() {
	if stdatomic.load_u64(&r.built) == 1 {
		return
	}
	mut rr := unsafe { r }
	rr.mu.@lock()
	defer {
		rr.mu.unlock()
	}
	if r.built == 1 {
		return
	}
	mut docs := unsafe { r.docs }
	if docs.cap < r.roots.len {
		docs = []ColdDoc{cap: r.roots.len}
	} else {
		unsafe { docs.grow_len(-docs.len) }
	}
	for k in r.order {
		root := r.roots[k] or { continue }
		docs << ColdDoc{
			key:  k
			root: root
			blob: k in r.blobs
		}
	}
	if docs.len != r.roots.len {
		rr.onew_build()
		for k, root in r.roots {
			if k !in r.onew {
				docs << ColdDoc{
					key:  k
					root: root
					blob: k in r.blobs
					over: true
				}
			}
		}
	}
	mut als := unsafe { r.als }
	if als.cap < r.avals.len {
		als = []ColdAlias{cap: r.avals.len}
	} else {
		unsafe { als.grow_len(-als.len) }
	}
	for a in r.aorder {
		v := r.avals[a] or { continue }
		als << ColdAlias{
			name:  a
			value: v
		}
	}
	if als.len != r.avals.len {
		rr.anew_build()
		for a, v in r.avals {
			if a !in r.anew {
				als << ColdAlias{
					name:  a
					value: v
					over:  true
				}
			}
		}
	}
	rr.docs = docs
	rr.als = als
	stdatomic.store_u64(&rr.built, 1)
}

// onew_build / anew_build — the order's keys (caller holds mu; only when
// the level has overrides)
fn (mut r RefsRaw) onew_build() {
	if r.onew.len > 0 || r.order.len == 0 {
		return
	}
	for k in r.order {
		r.onew[k] = true
	}
}

fn (mut r RefsRaw) anew_build() {
	if r.anew.len > 0 || r.aorder.len == 0 {
		return
	}
	for a in r.aorder {
		r.anew[a] = true
	}
}

// drec / arec — a found key's record, assigned lazily
fn (r &RefsRaw) drec(key string) int {
	mut rr := unsafe { r }
	rr.mu.@lock()
	defer {
		rr.mu.unlock()
	}
	if i := r.lzdp[key] {
		return raw_lz_base + i
	}
	rr.lzdp[key] = r.lzd.len
	rr.lzd << key
	return raw_lz_base + r.lzd.len - 1
}

fn (r &RefsRaw) arec(name string) int {
	mut rr := unsafe { r }
	rr.mu.@lock()
	defer {
		rr.mu.unlock()
	}
	if i := r.lzap[name] {
		return raw_lz_base + i
	}
	rr.lzap[name] = r.lza.len
	rr.lza << name
	return raw_lz_base + r.lza.len - 1
}

fn (r &RefsRaw) dkey(rec int) string {
	if rec >= raw_lz_base {
		mut rr := unsafe { r }
		rr.mu.@lock()
		k := r.lzd[rec - raw_lz_base]
		rr.mu.unlock()
		return k
	}
	r.lists()
	return r.docs[rec].key
}

fn (r &RefsRaw) droot(rec int) []u8 {
	if rec >= raw_lz_base {
		return r.roots[r.dkey(rec)] or { []u8{} }
	}
	r.lists()
	return r.docs[rec].root
}

fn (r &RefsRaw) dover(rec int) bool {
	if rec >= raw_lz_base {
		if r.order.len == r.roots.len {
			return false // no override at this level
		}
		k := r.dkey(rec)
		mut rr := unsafe { r }
		rr.mu.@lock()
		rr.onew_build()
		o := k !in r.onew
		rr.mu.unlock()
		return o
	}
	r.lists()
	return r.docs[rec].over
}

fn (r &RefsRaw) aname(rec int) string {
	if rec >= raw_lz_base {
		mut rr := unsafe { r }
		rr.mu.@lock()
		n := r.lza[rec - raw_lz_base]
		rr.mu.unlock()
		return n
	}
	r.lists()
	return r.als[rec].name
}

fn (r &RefsRaw) avalue(rec int) string {
	if rec >= raw_lz_base {
		return r.avals[r.aname(rec)] or { '' }
	}
	r.lists()
	return r.als[rec].value
}

fn (r &RefsRaw) aover(rec int) bool {
	if rec >= raw_lz_base {
		if r.aorder.len == r.avals.len {
			return false
		}
		n := r.aname(rec)
		mut rr := unsafe { r }
		rr.mu.@lock()
		rr.anew_build()
		o := n !in r.anew
		rr.mu.unlock()
		return o
	}
	r.lists()
	return r.als[rec].over
}

// sorted — the sorted views, built by the first asker (any thread: free
// readers too, hence the lock)
fn (r &RefsRaw) sorted() &RawSorted {
	r.lists()
	mut rr := unsafe { r }
	rr.mu.@lock()
	defer {
		rr.mu.unlock()
	}
	if r.sv != unsafe { nil } {
		return r.sv
	}
	mut sv := &RawSorted{}
	mut dk := []RawKey{cap: r.docs.len}
	for i, d in r.docs {
		dk << RawKey{d.key, i}
	}
	dk.sort(a.k < b.k)
	ds := dk.map(it.i)
	mut ak := []RawKey{cap: r.als.len}
	for i, a in r.als {
		ak << RawKey{a.name, i}
	}
	ak.sort(a.k < b.k)
	as_ := ak.map(it.i)
	mut dd := r.ddead.keys()
	dd.sort()
	mut ad := r.adead.keys()
	ad.sort()
	sv.ds = ds
	sv.as_ = as_
	sv.dd = dd
	sv.ad = ad
	rr.sv = sv
	return sv
}

struct RawKey {
	k string
	i int
}

// alias_lower — the first position in name order whose name is >= s
fn (sv &RawSorted) alias_lower(r &RefsRaw, s string) int {
	mut lo := 0
	mut hi := sv.as_.len
	for lo < hi {
		mid := (lo + hi) / 2
		if r.als[sv.as_[mid]].name < s {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

fn raw_lower(a []string, s string) int {
	mut lo := 0
	mut hi := a.len
	for lo < hi {
		mid := (lo + hi) / 2
		if a[mid] < s {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// cold_refs_raw_encode — the image the freeze would have encoded (the job's)
fn cold_refs_raw_encode(rp &RefsRaw) []u8 {
	mut r := unsafe { rp }
	r.lists()
	r.eb.b = []u8{} // the image is the level's own
	cold_refs_encode_level_into(mut r.eb, r.docs, r.als, r.erased, r.ddead.keys(), r.adead.keys(),
		r.live_d, r.live_a)
	img := r.eb.b
	r.eb.b = []u8{}
	return img
}

// store_ckpt_scratch_back — the encode scratches a job's raw level and raw
// tail borrowed, back to the store (caller holds the op-lock; the job is done)
fn store_ckpt_scratch_back(mut ms MemStore, job &CkptJob) {
	for l in job.levels {
		if l.raw != unsafe { nil } {
			mut r := l.raw
			ms.ck_eb = store_ck_eb_keep(r.eb)
			r.eb = ColdEncBuf{}
			// the lists back too: the encoded level reads its image, and no
			// reader holds the raw level past the adopt (cold_retire)
			store_ck_keep_lists(mut ms, r.docs, r.als)
			r.docs = []ColdDoc{}
			r.als = []ColdAlias{}
			stdatomic.store_u64(&r.built, 0)
		}
	}
	for sg in job.segs {
		if sg.raw != unsafe { nil } {
			mut r := sg.raw
			ms.ck_lin = store_ck_lin_keep(r.sc)
			r.sc = LinEncScratch{}
		}
	}
}
