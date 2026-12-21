@[has_globals]
module store

// journal_run_miss.v — cx-platform-store#176 item 3 (design-store151n 12-10, open item 3): the
// bound on store:delete-doc's miss path (journal_run_erase.v jrun_find_payload). The miss
// scanned every frame of every stream of the run directory and hashed its payload: linear
// in the journal (ERASE-MISS-176: 70 ms file:// at 12,000 laned records, ~9 s at 1.5 M), and
// blind to a stream the directory let go (#151 P6: a wholly sealed stream leaves the
// directory and is read through its list alias) — a delete of such a payload answered
// `deleted false` and did not erase.
//
// Now each run has an ADDRESS FILTER: the sorted first 4 bytes of its frames' payload
// digests (4 B a frame). A miss probes every run's filter (a binary search) and reads frames
// only where a filter answers "maybe" (count / 2^32 a run for an absent address: ~1e-6 for a
// 4,096-frame run); a "maybe" is confirmed against the frames a reader is served
// (jrn_run_find), so the answer is the old scan's. Soundness: a filter holds a key for every
// frame of its run when it is built, and it is used only while the run is that run —
//   - a sealed run object never changes (its blob address names its bytes): its filter is
//     kept by that address in one process-wide cache (it outlives a directory reload);
//   - a run of the directory not sealed (mem://, the active log, a staged run) is kept on
//     its JrnRunRef with the (first seq, count, chain head) it was built at, and used only
//     while the ref still has them: the head is the chain hash after the run's last frame,
//     and every entry's hash covers its payload address, so the same three mean the same
//     payloads; a run that grew or was cut is filtered again;
//   - a run read short (a seq no reader can be served) gets no kept filter.
// The universe is the reader's: the directory's runs and every list alias's rows (the
// streams it let go, and the sealed start of a stream back in it).
//
// THE FIRST MISS (dispatcher 12-10): a sealed run's filter is also on disk, so a process's
// first miss reads filters, never runs. The seal (store_jrun_seal and the background seal's
// adoption) hashes each frame's payload as it splices it (jrun_splice_record; the run
// object's bytes are unchanged) and puts ONE SIDECAR a seal in the seal's commit: a blob
// `cxjmf2` + for each run object it put: its blob address, first seq, frame count and sorted
// keys reduced and Rice-coded in buckets of ~64 with a table of where each bucket starts
// (~1.75 B a frame + ~40 B a run; jrun_miss_side_p; a lookup decodes one bucket in place,
// cx-platform-store#180), named by the alias cx-journal/runf/<the sidecar's own
// digest> (self-naming: an alias that names another blob is skipped). A miss that meets a
// sealed run with no kept filter reads every sidecar once a process (store_get_blob_local
// verifies each blob's digest); a sidecar entry is used for a run only when it names that
// run object's address, starts at its first seq, and holds a key for each of its frames —
// else, and for a run no sidecar names (sealed before sidecars, or put by a compaction that
// writes none), the filter is built from the run object as before and written back in one
// sidecar (a writable store). A sidecar holds digest prefixes, never payload bytes: an
// erased payload's bytes are not in it (its 4-byte prefix stays, as its full address stays
// in its entry). A sidecar lives as long as its runs: a miss that reads a sidecar naming a
// run object no longer in the store writes it again without that run (or drops it when none
// is left), and jrun_miss_side_sweep does the same for every sidecar (a compaction that
// drops run objects calls it).
import cx
import crypto.sha256
import encoding.hex
import sync

// JrunMissF — one run's filter: its frames' payload keys, sorted
@[heap]
struct JrunMissF {
	first_seq int
	count     int
	head      string
	keys      []u32
	side      bool // read from a sidecar (checked against the run it is used for)
	range     u64  // a sidecar's: its keys are reduced to [0, range) (0: the keys whole)
	// cx-platform-store#180: a sidecar's filter is not decoded: `raw` is the sidecar blob,
	// `off_at` the byte of its bucket table (nb u32 bit offsets, little-endian), `bits_at`
	// and `bits_n` its Rice bits (bytes); a lookup decodes the one bucket its key falls in
	raw     string
	off_at  int
	nb      int
	bits_at int
	bits_n  int
}

fn (f &JrunMissF) has(qk u32) bool {
	if f.raw != '' {
		return f.side_has(u64((u64(qk) * f.range) >> 32))
	}
	q := if f.range == 0 { qk } else { u32((u64(qk) * f.range) >> 32) }
	mut lo := 0
	mut hi := f.keys.len
	for lo < hi {
		m := (lo + hi) / 2
		k := f.keys[m]
		if k == q {
			return true
		}
		if k < q {
			lo = m + 1
		} else {
			hi = m
		}
	}
	return false
}

// the sealed runs' filters by run blob address, and the list aliases' rows by list blob
// address (both blobs never change)
@[heap]
struct JrunMissCache {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	runs  map[string]&JrunMissF
	lists map[string][]JrunSealed
	sides map[string]bool // the sidecar blobs read (or written) by this process
	n     int // keys held
}

const jrun_miss_cache = &JrunMissCache{}

const jrun_miss_cache_max = 1 << 23 // 32 MiB of keys

const jrun_miss_side_pre = 'cx-journal/runf/'

const jrun_miss_side_magic = 'cxjmf2'

fn jrun_miss_cache_get() &JrunMissCache {
	return unsafe { jrun_miss_cache }
}

// jrun_miss_cache_reset — the process-wide filters forgotten (a test's fresh process)
fn jrun_miss_cache_reset() {
	mut c := jrun_miss_cache_get()
	c.mu.lock()
	c.runs = map[string]&JrunMissF{}
	c.lists = map[string][]JrunSealed{}
	c.sides = map[string]bool{}
	c.n = 0
	c.mu.unlock()
}

// READ only in the product: the runs whose frames a miss read (a test's count)
__global g_jrun_miss_built = u64(0)

// READ only in the product (cx-platform-store#180, a test's count): the sidecar lookups and
// the keys they decoded
__global g_jrun_miss_side_probes = u64(0)
__global g_jrun_miss_side_keys = u64(0)

// jrun_miss_key — the filter key of a payload address ('<default algo>:<hex>'); none: no
// laned payload can have it (jrun_payload_addr writes the default algo, lowercase hex)
fn jrun_miss_key(addr string) ?u32 {
	pre := cx.cx_default_hash_algo
	if addr.len < pre.len + 9 || !addr.starts_with(pre) || addr[pre.len] != `:` {
		return none
	}
	mut q := u32(0)
	for i in pre.len + 1 .. pre.len + 9 {
		c := addr[i]
		d := if c >= `0` && c <= `9` {
			u32(c - `0`)
		} else if c >= `a` && c <= `f` {
			u32(c - `a` + 10)
		} else {
			return none
		}
		q = (q << 4) | d
	}
	return q
}

// jrun_miss_key_at — the filter key of a payload's `n` bytes at `p` (its address's first 4
// bytes: the SHA-256 state's first word), with no allocation (crypto.sha256.sum256 allocated
// ~370 B a frame: store_journal_growth_158 carved 14.8 MB by 192,000 records against 9.1 on
// store main, cx-platform-store#180)
fn jrun_miss_key_at(p &u8, n int) u32 {
	return jrun_sha256_state(p, n)[0]
}

// jrun_sha256_state — the SHA-256 state of `n` bytes at `p`, with no allocation: the blocks
// in place, the padded tail on the stack (jrun_miss_key_at's, and jrun_payload_addr's:
// cx-platform-store#189)
@[direct_array_access]
fn jrun_sha256_state(p &u8, n int) [8]u32 {
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	full := n / 64
	if full > 0 {
		jrun_sha256_step(&st[0], p, full)
	}
	rem := n - full * 64
	mut tail := [128]u8{}
	if rem > 0 {
		unsafe { vmemcpy(&tail[0], p + full * 64, rem) }
	}
	tail[rem] = 0x80
	tot := if rem < 56 { 64 } else { 128 }
	bits := u64(n) << 3
	for i in 0 .. 8 {
		tail[tot - 1 - i] = u8(bits >> u64(8 * i))
	}
	jrun_sha256_step(&st[0], &tail[0], tot / 64)
	return st
}

fn C.v_sha256_block_x86(state &u32, data &u8, nblocks usize) int

// jrun_sha256_step — `nblocks` 64-byte blocks into `state`: the ARMv8 step, else x86's SHA-NI
// step (crypto.sha256's, CPUID-chosen; the soft compression took the x86 seal at 12,000
// records from 51.8 to 170.6 ms), else jrn_sha256_blocks_sw (journal_sha256_sw.v)
@[inline]
fn jrun_sha256_step(state &u32, data &u8, nblocks int) {
	if unsafe { C.v_sha256_block_arm64(state, data, usize(nblocks)) } == 1 {
		return
	}
	if unsafe { C.v_sha256_block_x86(state, data, usize(nblocks)) } == 1 {
		return
	}
	jrn_sha256_blocks_sw(state, data, nblocks)
}

fn jrun_miss_key_of(payload string) u32 {
	return jrun_miss_key_at(payload.str, payload.len)
}

fn jrun_miss_filter(first_seq int, count int, head string, mut keys []u32) &JrunMissF {
	keys.sort()
	g_jrun_miss_built++
	return &JrunMissF{
		first_seq: first_seq
		count:     count
		head:      head
		keys:      keys
	}
}

// JrunMissEnt — a sealed run object's filter, as a sidecar holds it
struct JrunMissEnt {
	key string // the run object's blob address
	f   &JrunMissF
}

// JrunMissCtx — one miss: whether it read the sidecars, and the filters it built from run
// objects (written back in one sidecar)
struct JrunMissCtx {
mut:
	loaded bool
	wb     []JrunMissEnt
}

// jrun_miss_fits — filter `f` of a sealed run object serves the run of seqs lo..hi
fn jrun_miss_fits(f &JrunMissF, lo int, hi int) bool {
	return !f.side || (f.first_seq == lo && f.count >= hi - lo + 1)
}

fn jrun_miss_cached(key string) &JrunMissF {
	mut c := jrun_miss_cache_get()
	c.mu.lock()
	f := c.runs[key] or { unsafe { &JrunMissF(nil) } }
	c.mu.unlock()
	return f
}

// jrun_miss_keep — filter `f` of run object `key` kept (over a sidecar's that did not fit)
fn jrun_miss_keep(key string, f &JrunMissF) {
	mut c := jrun_miss_cache_get()
	c.mu.lock()
	if old := c.runs[key] {
		if !old.side || f.side {
			c.mu.unlock()
			return
		}
		c.n -= old.held()
	}
	if c.n + f.held() <= jrun_miss_cache_max {
		c.runs[key] = f
		c.n += f.held()
	}
	c.mu.unlock()
}

// jrun_miss_sealed — the filter of sealed run object `key` for its run of seqs lo..hi: kept,
// else from the sidecars (read once a miss), else built from the object (and noted for the
// write-back); none when the object cannot be read (no reader is served its frames either)
fn jrun_miss_sealed(msh &MemStore, key string, lo int, hi int, mut mc JrunMissCtx) ?&JrunMissF {
	f0 := jrun_miss_cached(key)
	if f0 != unsafe { nil } && jrun_miss_fits(f0, lo, hi) {
		return f0
	}
	if !mc.loaded {
		mc.loaded = true
		jrun_miss_sides_load(msh)
		f1 := jrun_miss_cached(key)
		if f1 != unsafe { nil } && jrun_miss_fits(f1, lo, hi) {
			return f1
		}
	}
	f := jrun_miss_built(msh, key) or { return none }
	mc.wb << JrunMissEnt{key, f}
	return f
}

// jrun_miss_built — the filter of sealed run object `key` built from the object, and kept
fn jrun_miss_built(msh &MemStore, key string) ?&JrunMissF {
	run := jrun_sealed_read(msh, key) or { return none }
	mut keys := []u32{cap: run.frames.len}
	for fr in run.frames {
		keys << jrun_miss_key_frame(fr)
	}
	f := jrun_miss_filter(run.first_seq, run.frames.len, '', mut keys)
	jrun_miss_keep(key, f)
	return f
}

// jrun_miss_exact — a sealed run whose sidecar filter said "maybe" for a payload it does not
// hold (a reduced key's false maybe: about 1 in 4,096 a run and address): its filter built
// from the object and kept over the sidecar's, so a later miss of that address does not read
// the run again (cx-platform-store#180; journal_run_erase_cost_176's later misses)
fn jrun_miss_exact(msh &MemStore, key string) {
	f0 := jrun_miss_cached(key)
	if f0 == unsafe { nil } || !f0.side {
		return
	}
	jrun_miss_built(msh, key) or {}
}

// ── the sidecars ────────────────────────────────────────────────────────────

// JrunSideRaw — a sidecar entry as the seal holds it: the run object's address, first seq,
// frame count, and where its keys, already encoded (jrun_miss_side_enc_run: table, bit length,
// bits), stand in the seal's one encoding buffer (bytes at..at + n) (cx-platform-store#180: a
// seal adds no live bytes — store_journal_live_flat_2037 — and no array a run — growth_158)
struct JrunSideRaw {
	key       string
	first_seq int
	count     int
	at        int
	n         int
}

// a sidecar's keys: each run's sorted 32-bit keys reduced to [0, count << P) (r = q * range
// >> 32: monotonic, so a key in the run reduces to a value in the set — a reduced filter
// answers "maybe" for every frame's payload), their gaps Rice-coded with parameter P: ~P + 1.6
// bits a frame (1.7 B at P = 12), a "maybe" for an absent address 2^-P a run.
// cx-platform-store#180: the values are cut in buckets of 2^(P + 6) (~64 keys each); each
// bucket's first gap is from the bucket's base and a table holds where each bucket's bits
// start (4 B a bucket, ~0.06 B a frame), so a lookup decodes one bucket, never the run
const jrun_miss_side_p = 12

const jrun_miss_side_bshift = jrun_miss_side_p + 6

// JrunBits — a bit writer (most significant bit first)
struct JrunBits {
mut:
	b   []u8
	cur u32
	n   int
}

fn (mut w JrunBits) put(v u32, nbits int) {
	for i := nbits - 1; i >= 0; i-- {
		w.cur = (w.cur << 1) | ((v >> u32(i)) & 1)
		w.n++
		if w.n == 8 {
			w.b << u8(w.cur)
			w.cur = 0
			w.n = 0
		}
	}
}

fn (w &JrunBits) at() int {
	return w.b.len * 8 + w.n
}

fn (mut w JrunBits) flush() {
	if w.n > 0 {
		w.b << u8(w.cur << u32(8 - w.n))
		w.cur = 0
		w.n = 0
	}
}

fn jrun_miss_range(count int) u64 {
	return u64(count) << u64(jrun_miss_side_p)
}

fn jrun_miss_nb(count int) int {
	return int((jrun_miss_range(count) + (u64(1) << jrun_miss_side_bshift) - 1) >> jrun_miss_side_bshift)
}

// held — the keys a filter holds (the cache's measure)
fn (f &JrunMissF) held() int {
	return if f.raw != '' { f.count } else { f.keys.len }
}

// side_has — reduced value `r` is in the sidecar filter: its bucket's gaps decoded until one
// reaches `r`
fn (f &JrunMissF) side_has(r u64) bool {
	b := int(r >> jrun_miss_side_bshift)
	if b >= f.nb {
		return false
	}
	start := jrun_le32(f.raw, f.off_at + 4 * b)
	end := if b + 1 < f.nb { jrun_le32(f.raw, f.off_at + 4 * (b + 1)) } else { f.bits_n * 8 }
	if start > end || end > f.bits_n * 8 {
		return true // a table that does not fit its bits: "maybe" (the reader's view decides)
	}
	p := f.raw.str
	base := f.bits_at * 8
	g_jrun_miss_side_probes++
	mut bit := start
	mut v := u64(b) << jrun_miss_side_bshift
	for bit < end {
		mut qn := u64(0)
		for bit < end {
			x := base + bit
			one := unsafe { (p[x >> 3] >> u8(7 - (x & 7))) & 1 }
			bit++
			if one == 0 {
				break
			}
			qn++
		}
		if bit + jrun_miss_side_p > end {
			return false // the last bucket's flush padding (under 8 bits; a code takes 1 + P)
		}
		mut low := u64(0)
		for _ in 0 .. jrun_miss_side_p {
			x := base + bit
			low = (low << 1) | u64(unsafe { (p[x >> 3] >> u8(7 - (x & 7))) & 1 })
			bit++
		}
		v += (qn << u64(jrun_miss_side_p)) | low
		g_jrun_miss_side_keys++
		if v == r {
			return true
		}
		if v > r {
			return false
		}
	}
	return false
}

fn jrun_le32(s string, at int) int {
	return int(u32(s[at]) | (u32(s[at + 1]) << 8) | (u32(s[at + 2]) << 16) | (u32(s[at + 3]) << 24))
}

// jrun_miss_side_enc_run — run filter `keys` (sorted) appended to `out`: its bucket table (nb
// u32 bit offsets, little-endian), the bits' length in bytes (uvarint) and the Rice bits; the
// offsets and the length are counted first, so the bits go straight into `out`
fn jrun_miss_side_enc_run(mut out []u8, keys []u32) {
	rg := jrun_miss_range(keys.len)
	nb := jrun_miss_nb(keys.len)
	pp := u64(jrun_miss_side_p)
	// pass 1: each bucket's first bit, and the bits in all
	t0 := out.len
	for _ in 0 .. nb * 4 {
		out << 0
	}
	mut bits := u64(0)
	mut prev := u64(0)
	mut cb := -1
	for k in keys {
		r := (u64(k) * rg) >> 32
		kb := int(r >> jrun_miss_side_bshift)
		for cb < kb {
			cb++
			jrun_put_le32(mut out, t0 + 4 * cb, bits)
			prev = u64(cb) << jrun_miss_side_bshift
		}
		bits += ((r - prev) >> pp) + 1 + pp
		prev = r
	}
	for cb + 1 < nb {
		cb++
		jrun_put_le32(mut out, t0 + 4 * cb, bits)
	}
	nbytes := int((bits + 7) >> 3)
	jrn_run_put_uv(mut out, u64(nbytes))
	// pass 2: the bits
	out.ensure_cap(out.len + nbytes)
	mut cur := u32(0)
	mut n := 0
	prev = 0
	cb = -1
	mask := u64((1 << jrun_miss_side_p) - 1)
	for k in keys {
		r := (u64(k) * rg) >> 32
		kb := int(r >> jrun_miss_side_bshift)
		if kb > cb {
			cb = kb
			prev = u64(cb) << jrun_miss_side_bshift
		}
		d := r - prev
		prev = r
		// unary quotient (ones, then a zero), then P low bits
		for _ in 0 .. int(d >> pp) {
			cur = (cur << 1) | 1
			n++
			if n == 8 {
				out << u8(cur)
				cur = 0
				n = 0
			}
		}
		code := u32(d & mask) // the zero, then P bits: 1 + P bits, most significant first
		for i := jrun_miss_side_p; i >= 0; i-- {
			cur = (cur << 1) | ((code >> u32(i)) & 1)
			n++
			if n == 8 {
				out << u8(cur)
				cur = 0
				n = 0
			}
		}
	}
	if n > 0 {
		out << u8(cur << u32(8 - n))
	}
}

fn jrun_put_le32(mut b []u8, at int, v u64) {
	b[at] = u8(v)
	b[at + 1] = u8(v >> 8)
	b[at + 2] = u8(v >> 16)
	b[at + 3] = u8(v >> 24)
}

// jrun_miss_side_blob — the sidecar blob of `ents` (encoded in `enc`), in one allocation
fn jrun_miss_side_blob(ents []JrunSideRaw, enc []u8) string {
	pre := cx.cx_default_hash_algo + ':'
	mut size := jrun_miss_side_magic.len + 1 + 10
	for e in ents {
		size += 1 + 10 + e.key.len + 20 + e.n
	}
	mut b := []u8{cap: size}
	b << jrun_miss_side_magic.bytes()
	b << u8(jrun_miss_side_p)
	jrn_run_put_uv(mut b, u64(ents.len))
	for e in ents {
		// the run object's address: its 32 digest bytes when it is the default algo's
		raw := if e.key.starts_with(pre) && e.key.len == pre.len + 64 {
			hex.decode(e.key[pre.len..]) or { []u8{} }
		} else {
			[]u8{}
		}
		if raw.len == 32 {
			b << u8(1)
			b << raw
		} else {
			b << u8(0)
			jrn_run_put_str(mut b, e.key)
		}
		jrn_run_put_uv(mut b, u64(e.first_seq))
		jrn_run_put_uv(mut b, u64(e.count))
		unsafe { b.push_many(&enc[e.at], e.n) }
	}
	return unsafe { tos(b.data, b.len) }
}

// jrun_miss_side_encode — a sidecar of decoded filters (a miss's write-back)
fn jrun_miss_side_encode(ents []JrunMissEnt) string {
	mut raws := []JrunSideRaw{cap: ents.len}
	mut enc := []u8{}
	for e in ents {
		mut ks := e.f.keys.clone()
		ks.sort()
		at := enc.len
		jrun_miss_side_enc_run(mut enc, ks)
		raws << JrunSideRaw{e.key, e.f.first_seq, ks.len, at, enc.len - at}
	}
	return jrun_miss_side_blob(raws, enc)
}

// jrun_miss_side_decode — a sidecar's entries; each filter reads its bits in place (`raw`)
fn jrun_miss_side_decode(raw string) ![]JrunMissEnt {
	m := jrun_miss_side_magic
	if !raw.starts_with(m) || raw.len < m.len + 1 {
		return error('not a sidecar')
	}
	pp := int(raw[m.len])
	if pp != jrun_miss_side_p {
		return error('sidecar parameter ${pp}')
	}
	b := raw.str
	n := raw.len
	cnt, a1 := jrun_uvat(b, n, m.len + 1)
	if a1 < 0 || cnt > u64(n) {
		return error('short sidecar')
	}
	pre := cx.cx_default_hash_algo + ':'
	mut at := a1
	mut out := []JrunMissEnt{cap: int(cnt)}
	for _ in 0 .. int(cnt) {
		if at >= n {
			return error('short sidecar entry')
		}
		form := raw[at]
		at++
		mut key := ''
		if form == 1 {
			if at + 32 > n {
				return error('short sidecar key')
			}
			key = pre + raw[at..at + 32].bytes().hex()
			at += 32
		} else if form == 0 {
			ks0, kn, k1 := jrun_strat(b, n, at)
			if k1 < 0 {
				return error('short sidecar key')
			}
			key = raw[ks0..ks0 + kn]
			at = k1
		} else {
			return error('sidecar key form ${form}')
		}
		fs, f1 := jrun_uvat(b, n, at)
		if f1 < 0 || fs < 1 || fs > u64(max_i32) {
			return error('sidecar first seq')
		}
		c, c1 := jrun_uvat(b, n, f1)
		if c1 < 0 || c < 1 || c > u64(max_i32 >> jrun_miss_side_p) {
			return error('sidecar frame count')
		}
		nb := jrun_miss_nb(int(c))
		if nb > (n - c1) / 4 {
			return error('short sidecar table')
		}
		t1 := c1 + 4 * nb
		bl, b1 := jrun_uvat(b, n, t1)
		if b1 < 0 || bl > u64(n - b1) {
			return error('short sidecar bits')
		}
		at = b1 + int(bl)
		out << JrunMissEnt{key, &JrunMissF{
			first_seq: int(fs)
			count:     int(c)
			side:      true
			range:     jrun_miss_range(int(c))
			raw:       raw
			off_at:    c1
			nb:        nb
			bits_at:   b1
			bits_n:    int(bl)
		}}
	}
	return out
}

// jrun_miss_side_get — sidecar blob `key`, verified as store_get_blob_local verifies a blob
// (its bytes rehash to its address), with one copy, not three: the object's bytes are hashed
// in place and kept as the string (cx-platform-store#180: a first miss reads every sidecar)
fn jrun_miss_side_get(msh &MemStore, key string) !string {
	if !store_objgraph_active(msh) {
		return store_get_blob_local_view(msh, key)
	}
	mut m := unsafe { msh }
	store_lock_enter(mut m)
	defer {
		store_lock_exit(mut m)
	}
	if !store_root_is_blob(msh, key) {
		return error('E_STORE_NOT_FOUND: ${key}')
	}
	root := store_root(msh, key) or { return error('E_STORE_NOT_FOUND: ${key}') }
	getter := store_graph_getter(msh)
	payload := getter.get(root) or {
		return error('E_STORE_INTEGRITY_MISMATCH: blob object missing for ${key}')
	}
	rehash := cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(payload).hex())
	if rehash != key {
		return error('E_STORE_INTEGRITY_MISMATCH: blob ${key} rehashes to ${rehash}')
	}
	return unsafe { tos(payload.data, payload.len) }
}

// jrun_miss_side_name — the alias of sidecar blob `key`: its own digest
fn jrun_miss_side_name(key string) string {
	return jrun_miss_side_pre + key.all_after(':')
}

// jrun_miss_side_put — one sidecar of `ents` and its alias (a writable pack store; the seal
// calls it in its commit, a miss for the filters it built). A sidecar is a cache: a write
// that fails is skipped, never the seal's error.
fn jrun_miss_side_put(mut ms MemStore, ents []JrunMissEnt) {
	if ents.len == 0 || !jrun_miss_side_ok(ms) {
		return
	}
	jrun_miss_side_put_blob(mut ms, jrun_miss_side_encode(ents))
}

// jrun_miss_side_put_raw — one sidecar of the seal's entries (jrun_miss_side_put's rules)
fn jrun_miss_side_put_raw(mut ms MemStore, ents []JrunSideRaw, enc []u8) {
	if ents.len == 0 || !jrun_miss_side_ok(ms) {
		return
	}
	jrun_miss_side_put_blob(mut ms, jrun_miss_side_blob(ents, enc))
}

fn jrun_miss_side_ok(ms &MemStore) bool {
	return !ms.read_only && ms.backend != 'mem' && ms.obj_pack != unsafe { nil }
		&& ms.obj_pack.runs_ok()
}

fn jrun_miss_side_put_blob(mut ms MemStore, blob string) {
	key := store_put_blob_local(mut ms, blob) or { return }
	store_lock_enter(mut ms)
	store_alias_set_local(mut ms, jrun_miss_side_name(key), key)
	ms.flush_dirty = true
	store_lock_exit(mut ms)
}

// jrun_miss_sides_load — every sidecar this process has not read: its filters kept (a run
// object's own filter, when kept, stands); a sidecar naming a run object no longer in the
// store is written again without it (a writable store)
fn jrun_miss_sides_load(msh &MemStore) {
	jrun_miss_sides_walk(msh, false)
}

// jrun_miss_side_sweep — every sidecar read again: one that names a run object no longer in
// the store is written without it, or dropped (a compaction that drops run objects calls
// it, op-lock held or not)
pub fn jrun_miss_side_sweep(mut ms MemStore) {
	jrun_miss_sides_walk(ms, true)
}

fn jrun_miss_sides_walk(msh &MemStore, all bool) {
	if msh.backend == 'mem' || msh.obj_pack == unsafe { nil } || !msh.obj_pack.runs_ok() {
		return
	}
	mut ms := unsafe { msh }
	store_lock_enter(mut ms)
	pairs := store_alias_prefixed(ms, jrun_miss_side_pre)
	store_lock_exit(mut ms)
	mut c := jrun_miss_cache_get()
	for p in pairs {
		if p.len < 2 {
			continue
		}
		name, key := p[0], p[1]
		if !all {
			c.mu.lock()
			seen := key in c.sides
			c.mu.unlock()
			if seen {
				continue
			}
		}
		if name != jrun_miss_side_name(key) {
			continue // an alias that does not name its own blob is not a sidecar
		}
		raw := jrun_miss_side_get(msh, key) or { continue }
		ents := jrun_miss_side_decode(raw) or { continue }
		mut live := []JrunMissEnt{cap: ents.len}
		store_lock_enter(mut ms)
		for e in ents {
			if store_root_is_blob(msh, e.key) {
				live << e
			}
		}
		store_lock_exit(mut ms)
		for e in live {
			jrun_miss_keep(e.key, e.f)
		}
		c.mu.lock()
		c.sides[key] = true
		c.mu.unlock()
		if live.len < ents.len && !msh.read_only {
			store_lock_enter(mut ms)
			store_alias_delete_local(mut ms, name)
			store_delete_local(mut ms, key)
			ms.flush_dirty = true
			store_lock_exit(mut ms)
			jrun_miss_side_put(mut ms, live)
		}
	}
}

// JrunMissSpan — seqs lo..hi of a stream: a run whose filter answered "maybe", or (ref
// set) a directory run whose filter is to be built
struct JrunMissSpan {
	tenant string
	stream string
	lo     int
	hi     int
	ref    &JrnRunRef = unsafe { nil }
	head   string // a directory run's chain head when its filter is built
	key    string // a sealed run's object address
}

// jrun_miss_keys — the filter keys of the frames a reader is served for seqs lo..hi
// (jrn_run_find, as the old scan read them), and whether every seq was served
fn jrun_miss_keys(store_id int, tenant string, stream string, lo int, hi int) ([]u32, bool) {
	mut keys := []u32{cap: hi - lo + 1}
	mut whole := true
	mut seq := lo
	for seq <= hi {
		r, i := jrn_run_find(store_id, tenant, stream, seq) or {
			whole = false
			seq++
			continue
		}
		if i < 0 || i >= r.frames.len {
			whole = false
			seq++
			continue
		}
		for x in i .. r.frames.len {
			if seq > hi {
				break
			}
			keys << jrun_miss_key_frame(r.frames[x])
			seq++
		}
	}
	return keys, whole
}

// jrun_miss_confirm — the newest seq in lo..hi whose frame has payload address `addr` (0:
// none), the frames read as a reader is served them; the first one found is noted in the
// address memo (the delete that asked whether the store holds it, then erases it: a group's
// leaseholder, https://github.com/cx-home/cx-platform-store/issues/179, is a memo hit, not a
// second scan). With `first` it answers at the first. A seq of the span no run serves (an
// unreadable run object) raises: a delete that could not read what it had to read does not
// answer (cx-platform-store#181, JUDGED design-store151p 15:55 (3))
fn jrun_miss_confirm(store_id int, s JrunMissSpan, addr string, first bool) !int {
	mut seq := s.lo
	mut got := 0
	for seq <= s.hi {
		r, i := jrn_run_find(store_id, s.tenant, s.stream, seq) or {
			return error('journal erase: seq ${seq} of stream `${s.stream}` (tenant `${s.tenant}`) could not be read')
		}
		if i < 0 || i >= r.frames.len {
			return error('journal erase: seq ${seq} of stream `${s.stream}` (tenant `${s.tenant}`) is not in the run read for it')
		}
		for x in i .. r.frames.len {
			if seq > s.hi {
				break
			}
			if jrun_frame_payload_addr(r.frames[x]) == addr {
				if got == 0 {
					f := jrun_frame_from_run(r, x)
					jrun_memo_note(store_id, &f)
				}
				got = seq
				if first {
					return got
				}
			}
			seq++
		}
	}
	return got
}

// jrun_miss_list_err — jrun_miss_list, raising when the list cannot be read
fn jrun_miss_list_err(msh &MemStore, key string) ![]JrunSealed {
	mut c := jrun_miss_cache_get()
	c.mu.lock()
	if rows := c.lists[key] {
		c.mu.unlock()
		return rows
	}
	c.mu.unlock()
	rows := jrun_list_rows(msh, key) or {
		return error('journal erase: the run list ${key} could not be read: ${err.msg()}')
	}
	c.mu.lock()
	if key !in c.lists && c.n + rows.len <= jrun_miss_cache_max {
		c.lists[key] = rows
		c.n += rows.len
	}
	c.mu.unlock()
	return rows
}

fn jrun_miss_split(k string) (string, string) {
	cut := k.index_u8(0)
	if cut < 0 {
		return '', ''
	}
	return k[..cut], k[cut + 1..]
}

// jrun_find_payload_filtered — jrun_find_payload's scan, bounded by the runs' filters
fn jrun_find_payload_filtered(store_id int, addr string) bool {
	hits := jrun_payload_spans(store_id, addr, map[string]int{}, false) or { return true }
	return hits.len > 0
}

// jrun_payload_spans — the runs (as seq spans) a reader is served that hold a frame with
// payload address `addr` past `floor` (per stream key, the newest seq an erasure of it
// covers; cx-platform-store#181): the first one found, or with `all` every one, its `hi`
// the newest seq whose frame carries `addr` (the delete records, per stream, that frame's
// own seq). A run or list that cannot be read raises (JUDGED design-store151p 15:55 (3)).
fn jrun_payload_spans(store_id int, addr string, floor map[string]int, all bool) ![]JrunMissSpan {
	mut hits := []JrunMissSpan{}
	q := jrun_miss_key(addr) or { return hits }
	msh := store_lookup(store_id) or { return hits }
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return hits
	}
	mut maybe := []JrunMissSpan{}
	mut build := []JrunMissSpan{}
	mut sealed := []JrunMissSpan{} // a sealed directory run whose filter is not kept
	mut mc := JrunMissCtx{}
	mut c := jrun_miss_cache_get()
	// 1. the directory's runs (its lock, then the cache's: the cache's is taken last everywhere)
	dir.mu.rlock()
	for k, st in dir.streams {
		for r in st.runs {
			if r.count < 1 {
				continue
			}
			if r.sealed != '' {
				c.mu.lock()
				f := c.runs[r.sealed] or { unsafe { &JrunMissF(nil) } }
				c.mu.unlock()
				if f == unsafe { nil } || !jrun_miss_fits(f, r.first_seq, r.first_seq + r.count - 1) {
					t, s := jrun_miss_split(k)
					sealed << JrunMissSpan{
						tenant: t
						stream: s
						lo:     r.first_seq
						hi:     r.first_seq + r.count - 1
						key:    r.sealed
					}
				} else if f.has(q) {
					t, s := jrun_miss_split(k)
					maybe << JrunMissSpan{
						tenant: t
						stream: s
						lo:     r.first_seq
						hi:     r.first_seq + r.count - 1
						key:    r.sealed
					}
				}
				continue
			}
			f := r.miss
			if f != unsafe { nil } && r.head != '' && f.first_seq == r.first_seq
				&& f.count == r.count && f.head == r.head {
				if f.has(q) {
					t, s := jrun_miss_split(k)
					maybe << JrunMissSpan{
						tenant: t
						stream: s
						lo:     r.first_seq
						hi:     r.first_seq + r.count - 1
					}
				}
				continue
			}
			t, s := jrun_miss_split(k)
			build << JrunMissSpan{
				tenant: t
				stream: s
				lo:     r.first_seq
				hi:     r.first_seq + r.count - 1
				ref:    r
				head:   r.head
			}
		}
	}
	dir.mu.runlock()
	// 2. the directory's sealed runs not filtered yet
	for sp in sealed {
		f := jrun_miss_sealed(msh, sp.key, sp.lo, sp.hi, mut mc) or {
			maybe << sp // unreadable here: the reader's view decides
			continue
		}
		if f.has(q) {
			maybe << sp
		}
	}
	// 3. the directory's other runs not filtered (or changed) since: their frames as a reader
	// is served them; the filter is kept on the ref while the ref is still that run
	for sp in build {
		mut keys, whole := jrun_miss_keys(store_id, sp.tenant, sp.stream, sp.lo, sp.hi)
		f := jrun_miss_filter(sp.lo, sp.hi - sp.lo + 1, sp.head, mut keys)
		// a span not served whole is confirmed frame by frame (an unreadable seq raises there)
		if f.has(q) || !whole {
			maybe << sp
		}
		if whole && sp.head != '' {
			dir.mu.lock()
			mut r := sp.ref
			if r.first_seq == f.first_seq && r.count == f.count && r.head == f.head {
				r.miss = f
			}
			dir.mu.unlock()
		}
	}
	// 4. the streams' list aliases: the sealed runs of a stream the directory let go, or of
	// the sealed start of a stream back in it (a run also in the directory is probed twice,
	// by the same kept filter)
	if msh.backend != 'mem' && msh.obj_pack != unsafe { nil } && msh.obj_pack.runs_ok() {
		mut ms := unsafe { msh }
		store_lock_enter(mut ms)
		lists := store_alias_prefixed(ms, jrun_list_alias_pre)
		store_lock_exit(mut ms)
		for p in lists {
			if p.len < 2 {
				continue
			}
			for row in jrun_miss_list_err(msh, p[1])! {
				if row.count < 1 {
					continue
				}
				sp := JrunMissSpan{
					tenant: row.tenant
					stream: row.stream
					lo:     row.first_seq
					hi:     row.first_seq + row.count - 1
					key:    row.key
				}
				f := jrun_miss_sealed(msh, row.key, sp.lo, sp.hi, mut mc) or {
					maybe << sp
					continue
				}
				if f.has(q) {
					maybe << sp
				}
			}
		}
	}
	// the filters this miss built from run objects: one sidecar, so the next process reads it
	if mc.wb.len > 0 {
		mut ms := unsafe { msh }
		jrun_miss_side_put(mut ms, mc.wb)
	}
	// 5. a "maybe" is a hit only where a reader is served that payload past the floor
	for sp0 in maybe {
		fl := floor[jrn_run_key(sp0.tenant, sp0.stream)] or { 0 }
		if sp0.hi <= fl {
			continue
		}
		sp := JrunMissSpan{
			...sp0
			lo: if sp0.lo > fl { sp0.lo } else { fl + 1 }
		}
		got := jrun_miss_confirm(store_id, sp, addr, !all)!
		if got == 0 && sp0.key != '' {
			jrun_miss_exact(msh, sp0.key)
		}
		if got > 0 {
			hits << JrunMissSpan{
				...sp
				hi: got
			}
			if !all {
				return hits
			}
		}
	}
	return hits
}

// jrun_frame_payload_addr — a frame's payload address: kept in place for a frame in the
// erased form (https://github.com/cx-home/cx-platform-store/issues/176, run version 2),
// computed from the payload's bytes otherwise
fn jrun_frame_payload_addr(f JrnRunFrame) string {
	if f.erased != '' {
		return f.erased
	}
	return jrun_payload_addr(f.payload)
}

// jrun_miss_key_frame — jrun_miss_key_of for a frame, the erased form's kept address too
fn jrun_miss_key_frame(f JrnRunFrame) u32 {
	if f.erased != '' {
		return jrun_miss_key(f.erased) or { 0 }
	}
	return jrun_miss_key_of(f.payload)
}
