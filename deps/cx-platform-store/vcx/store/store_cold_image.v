@[has_globals]
module store

import os
import time
import sync.stdatomic
import cxstore

// store_cold_image.v — a mapped checkpoint image whose integrity is checked
// block by block, on first touch (cx-platform-store#15).
//
// The cold tiers (store_refs_cold.v, store_lineage_cold.v) are read in
// place; checking a whole image's CRC at open would make every open read
// the store's whole history again. The image therefore ends in a BLOCK
// TABLE — a CRC-32 per block of body — and a trailer whose own CRC names
// the image (the manifest's S record, the sidecar's C record). The open
// checks the trailer, the table and the header block; every other block is
// checked the first time a read touches it, once. A block is 4 KiB (one
// page): a lookup's binary search touches O(log n) of them, so the bytes an
// open and its first lookups check stay logarithmic in the image, not the
// image (an image written with 64 KiB blocks is still read — the trailer's
// block count says which). A block that does not
// match is corruption: it stops the process loudly (the lookup has no way
// to answer "unknown", and an absent answer would be a silently wrong one).
//
// Trailer layout, after the body:
//   u32[nb] block CRC-32s (block i = body[i*B .. min((i+1)*B, body)], B = 4 KiB,
//           or 64 KiB in an image written before cx-platform-store#15's levels)
//   u64 body length, u32 nb, u32 CRC-32 of (block table + body length + nb)

const cold_block = 4096
const cold_block_v1 = 65536

@[heap]
struct ColdImage {
mut:
	path    string
	data    []u8
	map_ptr voidptr
	map_len usize
	body    int
	tab     int
	nb      int
	okp     &u8 = unsafe { nil } // one byte per block: 1 = checked
	bs      int = cold_block // the block size the image was written with
	mem     bool // built in memory, not yet read from a file (#784 S2b)
	fd      int = -1 // the descriptor its renewals map from (renew), or -1
	touched i64 // bytes of the distinct pages its reads touched since its last renewal (ensure; a hint)
	tpg     &u8 = unsafe { nil } // one byte per cold_page of its mapping: 1 = touched since the last renewal
	npg     int // the pages tpg covers
	mcount  bool // its mapping is counted in g_cold_mapped_bytes
	// read through the cold block cache (store_cold_cache.v, cx-private#2037
	// M1): no mapping; `fd` held for its life, `tabd` its block table and
	// trailer (the file's bytes from `tab`), `id` its blocks' key
	cached bool
	id     u64
	// past the process's descriptor budget a cached image holds no descriptor:
	// each block it misses is read by open, pread, close (DESIGN-2037 M1 (D))
	fdless bool
	// a scan's view (cached_view): its blocks read by pread into a small
	// private direct-mapped buffer, never the shared cache, never a mapping
	view  bool
	vbuf  &u8  = unsafe { nil }
	vkeys &int = unsafe { nil } // per slot: block + 1, or 0
	vn    int // its slots
	vcap  int // CX_2037_MHOLD: its buffer's bytes (a held one may be larger than vn blocks)
	tabd   &u8 = unsafe { nil }
	fsize  int
	// cx-private#2037 LEVERS C1: the filters pinned for probes without the
	// cache's shard lock (store_cold_filter_pin.v) — per slot the filter's
	// offset (0 = free), its pinned copy's address (0 = filling, 1 = not
	// pinned) and its bytes; freed at the close
	nopin   bool // P8X: a level the precise stack filter covers pins no filter (C1)
	fpin_at [4]u64
	fpin_p  [4]u64
	fpin_n  [4]u64
}

// cold_page is the page the reads' touched count rounds to (16 KiB: the
// arm64 macOS page; on a 4 KiB page a touched 16 KiB counts whole — the
// count only errs toward a renewal). A page counts once until the renewal.
const cold_page = 16384

// cold_renew_budget_default — the bytes of pages the reads of a store's kept
// levels may touch before an adopt renews them (store_sfilt_adopt,
// cx-platform-store#26; store.md §10.1 Memory). A renewal drops what the
// reads made resident; under the budget the levels stay mapped as they are,
// so a commit whose batch read a few pages of most levels remaps none.
const cold_renew_budget_default = 8 * 1024 * 1024

__global (
	g_cold_renew_budget i64 // 0 = cold_renew_budget_default; < 0 = none (cold_renew_budget_set 0)
	g_cold_stack_walks  u64 // lookups that walked a cold stack's levels (tests read it, cx-private#2037)
	g_cold_walks_ul     u64 // P7X: those walked while a store's write lock was held (tests read it)
)

fn cold_stack_walks() u64 {
	return stdatomic.load_u64(&g_cold_stack_walks)
}

// cold_walk_count — one more lookup that walked a cold stack, counted again
// when it ran under a store's write lock (P7X, cx-private#2037: the walks an
// append still makes under the lock 64 writers want)
@[inline]
fn cold_walk_count() {
	stdatomic.add_u64(&g_cold_stack_walks, 1)
	if stdatomic.load_u64(&g_store_wl_held) > 0 {
		stdatomic.add_u64(&g_cold_walks_ul, 1)
		ap_walk_count()
	}
}

fn cold_walks_under_lock() u64 {
	return stdatomic.load_u64(&g_cold_walks_ul)
}

fn cold_renew_budget() i64 {
	b := g_cold_renew_budget
	return if b == 0 { i64(cold_renew_budget_default) } else if b < 0 { i64(0) } else { b }
}

// cold_renew_budget_set sets the budget (bytes; 0 = renew every kept level
// at every adopt, as before it) and answers the one it replaces.
fn cold_renew_budget_set(n i64) i64 {
	old := cold_renew_budget()
	g_cold_renew_budget = if n <= 0 { i64(-1) } else { n }
	return old
}

// cold_renew_due answers whether the touched bytes of a stack's kept images
// call for their renewal at this adopt.
fn cold_renew_due(touched i64) bool {
	return touched >= cold_renew_budget()
}

// cold_fd_max bounds the descriptors the mapped images of one process hold
// for their renewals (ColdImage.renew): a daemon with many stores and levels
// must not reach its descriptor limit, so a quarter of the process's own
// (RLIMIT_NOFILE soft limit; 64 at least, 4,096 at most — cx-platform-store#26:
// a store at 10,000,000 rows keeps more than 64 levels and segments, and the
// renewals past the 64th opened their images by path). Past it a renewal
// opens the file, maps and closes it.
const cold_fd_floor = 64
const cold_fd_ceil = 4096

__global (
	g_cold_fd_max int // 0 = not read yet
)

fn cold_fd_max() int {
	if g_cold_fd_max > 0 {
		return g_cold_fd_max
	}
	q := cold_fd_soft_limit() / 4
	n := if q < i64(cold_fd_floor) { cold_fd_floor } else if q > i64(cold_fd_ceil) { cold_fd_ceil } else { int(q) }
	g_cold_fd_max = n
	return n
}

__global (
	g_cold_fds_held    u64 // descriptors held by images for their renewals
	g_cold_renew_opens u64 // files opened by renewals, held or not
)

fn cold_fds_held() int {
	return int(stdatomic.load_u64(&g_cold_fds_held))
}

fn cold_renew_opens() int {
	return int(stdatomic.load_u64(&g_cold_renew_opens))
}

// cold_fd_take reserves one of the process's cold_fd_max held descriptors;
// false when they are all held. cold_fd_give returns it.
fn cold_fd_take() bool {
	if stdatomic.add_u64(&g_cold_fds_held, 1) > u64(cold_fd_max()) {
		stdatomic.sub_u64(&g_cold_fds_held, 1)
		return false
	}
	return true
}

fn cold_fd_give() {
	stdatomic.sub_u64(&g_cold_fds_held, 1)
}


// cx-private#2037 DESIGN-2037 M1: the cold block cache's bound (bytes; 0 =
// none: images map their files) and the bytes the images' own mappings span.
__global (
	g_cold_cache_cap    = i64(32 * 1024 * 1024)
	g_cold_mapped_bytes u64
)

// cold_cache_set_mb sets the cold block cache's bound in MiB (0: the images
// opened after map their files) and answers the one it replaces.
fn cold_cache_set_mb(mb int) int {
	old := int(g_cold_cache_cap / (1024 * 1024))
	g_cold_cache_cap = i64(mb) * 1024 * 1024
	if mb < old {
		cold_cache_trim()
	}
	return old
}

// cold_mapped_image_bytes — the bytes the open images' own mappings span
// (a walk's view is not counted: it is unmapped when the walk ends).
fn cold_mapped_image_bytes() i64 {
	return i64(stdatomic.load_u64(&g_cold_mapped_bytes))
}

// cold_seal_image appends the block table and trailer to the body `b` and
// answers the image's name (the trailer CRC, hex).
fn cold_seal_image(mut b []u8) string {
	body := b.len
	nb := (body + cold_block - 1) / cold_block
	tab_at := b.len
	for i in 0 .. nb {
		lo := i * cold_block
		hi := if lo + cold_block < body { lo + cold_block } else { body }
		// a view, not a slice: this V marks a sliced buffer for good, and a
		// later clear() or trim() of it then drops the buffer instead of
		// keeping it — an image a session holds and refills
		// (cx-platform-store#99) would be allocated anew at every seal
		refs_put_u32(mut b, int(cxstore.crc32_ieee(cold_buf_view(b, lo, hi - lo))))
	}
	cold_put_u64(mut b, body)
	refs_put_u32(mut b, nb)
	t := cxstore.crc32_ieee(cold_buf_view(b, tab_at, b.len - tab_at))
	refs_put_u32(mut b, int(t))
	return '${t:08x}'
}

// cold_spill_chunk — the bytes a streamed image keeps in memory before its
// whole blocks go to the file (cx-platform-store#17)
const cold_spill_chunk = 1 << 20

// ColdSpill streams an image to its file while it is built (cx-platform-store#17):
// a background merge holds a chunk of its image, not the whole image, while the
// writer stages its next batch. Whole blocks past block 0 leave the builder's
// buffer as it grows, each with its block CRC; block 0 (where the builder
// patches its header last) stays in memory and is written again at the seal.
// The file is byte for byte the image cold_seal_image seals. A ColdSpill that
// is not open (ColdSpill{}) leaves the image in the buffer.
struct ColdSpill {
mut:
	f     os.File
	on    bool
	chunk int = cold_spill_chunk
	base  i64   // the file offset of the buffer's first byte, a block boundary
	head  []u8  // block 0, once it has left the buffer
	crcs  []u32 // the CRC of every block written, block 1 on
	sum   string // the sealed image's name (the trailer CRC, hex)
}

// cold_spill_open opens `path` for an image streamed to it; `chunk` bytes
// stay in memory before whole blocks are written.
fn cold_spill_open(path string, chunk int) !ColdSpill {
	f := os.create(path)!
	return ColdSpill{
		f:     f
		on:    true
		chunk: if chunk < cold_block { cold_block } else { chunk }
	}
}

// buf_cap — the capacity a builder's buffer starts with: the whole image
// in memory, a chunk and two blocks streamed
fn (sp &ColdSpill) buf_cap(whole int) int {
	return if sp.on { sp.chunk + 2 * cold_block } else { whole }
}

// pos — the image offset of the buffer's next byte
@[inline]
fn (sp &ColdSpill) pos(b []u8) i64 {
	return sp.base + i64(b.len)
}

// spill writes the buffer's whole blocks once it holds a chunk
@[inline]
fn (mut sp ColdSpill) spill(mut b []u8) ! {
	if sp.on && b.len >= sp.chunk + cold_block {
		sp.flush_blocks(mut b)!
	}
}

fn (mut sp ColdSpill) write(d []u8) ! {
	if d.len > 0 {
		unsafe { sp.f.write_full_buffer(d.data, usize(d.len))! }
	}
}

// flush_blocks writes the buffer's whole blocks and keeps the partial last
// one; block 0 is kept as the head and written as a placeholder
fn (mut sp ColdSpill) flush_blocks(mut b []u8) ! {
	start := if sp.base == 0 { cold_block } else { 0 }
	n := ((b.len - start) / cold_block) * cold_block
	if n <= 0 {
		return
	}
	// cx-platform-store#99: the blocks are read through views of the buffer
	// that mark nothing (cold_buf_view): a slice `b[i..j]` marks the buffer
	// as sliced, and the trim below then copies it — every flush re-copied
	// the buffer, which regrew from its tail: about two bytes of collected
	// memory a byte written
	if sp.base == 0 {
		sp.head = cold_buf_view(b, 0, cold_block).clone()
		sp.write(cold_buf_view(b, 0, cold_block))!
	}
	mut i := start
	for i < start + n {
		sp.crcs << cxstore.crc32_ieee(cold_buf_view(b, i, cold_block))
		i += cold_block
	}
	sp.write(cold_buf_view(b, start, n))!
	rest := b.len - (start + n)
	unsafe {
		C.memmove(b.data, &u8(b.data) + start + n, rest)
		b.trim(rest)
	}
	sp.base += i64(start + n)
}

// cold_buf_view — b[at .. at + n] as a view that marks nothing on `b` (no
// slice flag: a trim or shift of `b` keeps its buffer); valid until `b` is
// next written or trimmed
@[inline]
fn cold_buf_view(b []u8, at int, n int) []u8 {
	if at < 0 || n < 0 || at + n > b.len {
		panic('cold_buf_view: ${at}..${at + n} is outside the buffer of ${b.len}')
	}
	return unsafe { (&u8(b.data) + at).vbytes(n) }
}

// put_run appends `d` to the image a chunk at a time
// put_image_run appends [start, end) of image `im` — in place when it is
// mapped or in memory, through 1 MiB reads when it is cached (a scan view)
fn (mut sp ColdSpill) put_image_run(mut b []u8, im &ColdImage, start int, end int) ! {
	if !im.cached {
		im.ensure(start, end - start)
		sp.put_run(mut b, im.data[start..end])!
		return
	}
	im.crange(start, end - start)
	// P23X (CX_2037_CKLEAN): through a buffer of one block, not one the run's
	// size up to 1 MiB (most of a W1 checkpoint's lineage merge)
	piece := if cklean_on() { cold_block } else { 1048576 }
	mut buf := []u8{len: if end - start < piece { end - start } else { piece }}
	mut o := start
	for o < end {
		n := if end - o < buf.len { end - o } else { buf.len }
		im.cread(o, n, buf.data)
		sp.put_run(mut b, buf[..n])!
		o += n
	}
}

fn (mut sp ColdSpill) put_run(mut b []u8, d []u8) ! {
	if !sp.on {
		b << d
		return
	}
	// P23X (CX_2037_CKLEAN): a block at a time, so the buffer (a chunk and two
	// blocks) never grows past its capacity; a chunk at a time regrew it (twice
	// the chunk, a copy) at every run
	step := if cklean_on() { cold_block } else { sp.chunk }
	mut i := 0
	for i < d.len {
		j := if d.len - i > step { i + step } else { d.len }
		b << d[i..j]
		sp.spill(mut b)!
		i = j
	}
}

// set_u64 patches the header (block 0) wherever it is
fn (mut sp ColdSpill) set_u64(mut b []u8, at int, v i64) {
	if sp.base > 0 {
		cold_set_u64(mut sp.head, at, v)
	} else {
		cold_set_u64(mut b, at, v)
	}
}

// seal ends the image: in memory, cold_seal_image; streamed, the rest of the
// body, the block table and trailer, then block 0 patched over its
// placeholder. Answers the image's name (sp.sum too).
fn (mut sp ColdSpill) seal(mut b []u8) !string {
	if !sp.on {
		sp.sum = cold_seal_image(mut b)
		return sp.sum
	}
	if sp.base == 0 {
		sp.sum = cold_seal_image(mut b)
		sp.write(b)!
		return sp.sum
	}
	body := sp.base + i64(b.len)
	mut i := 0
	for i < b.len {
		hi := if i + cold_block < b.len { i + cold_block } else { b.len }
		sp.crcs << cxstore.crc32_ieee(cold_buf_view(b, i, hi - i))
		i = hi
	}
	sp.write(b)!
	mut tab := []u8{cap: 4 * (sp.crcs.len + 1) + 16}
	refs_put_u32(mut tab, int(cxstore.crc32_ieee(sp.head)))
	for c in sp.crcs {
		refs_put_u32(mut tab, int(c))
	}
	cold_put_u64(mut tab, body)
	refs_put_u32(mut tab, sp.crcs.len + 1)
	t := cxstore.crc32_ieee(tab)
	refs_put_u32(mut tab, int(t))
	sp.write(tab)!
	sp.f.write_to(0, sp.head)!
	sp.sum = '${t:08x}'
	return sp.sum
}

// land flushes the streamed image's file plain (image_sync, as ckpt_write
// lands an image) and closes it
fn (mut sp ColdSpill) land() ! {
	sp.land_at(true)!
}

// land_at closes the streamed image's file, synced plain only when `sync`:
// a foreground seal at durability `none` passes false, as
// store_write_bytes_image does (cx-platform-store#47)
fn (mut sp ColdSpill) land_at(sync bool) ! {
	sp.f.flush()
	ok := !sync || cxstore.image_sync(sp.f.fd)
	sp.f.close()
	sp.on = false
	if !ok {
		return error('fsync failed')
	}
}

// abort closes the file of an image that will not be landed
fn (mut sp ColdSpill) abort() {
	if sp.on {
		sp.f.close()
		sp.on = false
	}
}

// cold_image_mem wraps an image built in memory (cx-private#784 S2b: the
// group-commit leader adopts a checkpoint's new refs level and lineage
// segment at once, before the background writer has put them on disk). The
// bytes are the encoder's own, so every block is marked checked; close()
// unmaps nothing.
fn cold_image_mem(img []u8, name string) !&ColdImage {
	size := img.len
	if size < 16 + 8 {
		return error('image ${name} is truncated (${size} bytes)')
	}
	nb := cold_u32(img, size - 8)
	body := int(cold_u64(img, size - 16))
	tab := size - 16 - 4 * nb
	if nb < 1 || body < 8 || tab != body || nb != (body + cold_block - 1) / cold_block {
		return error('image ${name} is malformed (trailer)')
	}
	mut im := &ColdImage{
		path: name
		data: img
		body: body
		tab:  tab
		nb:   nb
		bs:   cold_block
		mem:  true
	}
	im.okp = unsafe { &u8(vcalloc(nb)) }
	unsafe { vmemset(im.okp, 1, nb) }
	return im
}

// cold_image_open maps the image at `path`, checks its trailer against
// `want` and its table, and checks the header block.
fn cold_image_open(path string, want string, what string) !&ColdImage {
	size := int(os.file_size(path))
	if size < 16 + 8 {
		return error('${what} ${os.base(path)} is truncated (${size} bytes)')
	}
	cim, cok := cold_image_cached(path, size, want, what)!
	if cok {
		return cim
	}
	data, ptr, mlen := cold_map(path, size)!
	mut im := &ColdImage{
		path:    path
		data:    data
		map_ptr:   ptr
		map_len:   mlen
	}
	t := u32(cold_u32(data, size - 4))
	nb := cold_u32(data, size - 8)
	body := int(cold_u64(data, size - 16))
	tab := size - 16 - 4 * nb
	mut bs := cold_block
	if nb == (body + cold_block_v1 - 1) / cold_block_v1 {
		bs = cold_block_v1 // also every one-block image: the same bytes either way
	}
	if nb < 1 || body < 8 || tab != body || nb != (body + bs - 1) / bs {
		im.close()
		return error('${what} ${os.base(path)} is malformed (trailer)')
	}
	got := cxstore.crc32_ieee(data[tab..size - 4])
	if got != t || '${got:08x}' != want {
		im.close()
		return error('${what} ${os.base(path)} does not match the manifest (crc ${got:08x}, trailer ${t:08x}, manifest names ${want})')
	}
	im.body = body
	im.tab = tab
	im.nb = nb
	im.bs = bs
	stdatomic.add_u64(&g_cold_mapped_bytes, int(mlen))
	im.mcount = mlen > 0
	im.okp = unsafe { &u8(vcalloc(nb)) }
	im.npg = int((mlen + usize(cold_page) - 1) / usize(cold_page))
	if im.npg > 0 {
		im.tpg = unsafe { &u8(vcalloc(im.npg)) }
	}
	if !im.block_ok(0) {
		im.close()
		return error('${what} ${os.base(path)} does not match the manifest (block 0 CRC mismatch)')
	}
	return im
}

// g_cold_free_readers — threads reading cold images with NO store lock held
// (cold_free_read_enter .. cold_free_read_exit); g_cold_closing — images being
// unmapped right now. A free reader registers while it still holds the
// store's op-lock — so the stack it took from the store is the store's, its
// levels mapped — and reads after letting the lock go; an image's close waits
// for the free readers to leave before it unmaps, and a reader that finds a
// close under way does not read. Either the reader sees the close or the
// close sees the reader (both are counted before either looks), so no free
// reader reads an unmapped image (cx-private#2037 W2: a first touch's cold
// lookups, off the store's lock).
__global (
	g_cold_free_readers u64
	g_cold_closing      u64
	g_cold_claims_lost  u64
)

// cold_claim_first — whether the caller is the first to claim a one-time
// build (a level's memo or dead filter): the others go on without it
// meanwhile. The first is the one the fetch-add itself answers 0 (cx-private
// #2037 P7X-FIX2): sync.stdatomic.add_u64 re-reads the counter after its add,
// so two claimers adding together both read 2 and the build was lost for
// good. g_cold_claims_lost counts the first claims that re-read would have
// missed (CX_COLD_STATS claims-lost=).
fn cold_claim_first(claim &u64) bool {
	if C.atomic_fetch_add_u64(voidptr(claim), 1) != 0 {
		return false
	}
	if stdatomic.load_u64(claim) != 1 {
		stdatomic.add_u64(&g_cold_claims_lost, 1)
	}
	return true
}

// cold_free_read_enter — called with the store's op-lock held, before a read
// of the store's cold stack that will run with the lock let go. False: an
// image is being closed; the caller reads nothing off the lock.
fn cold_free_read_enter() bool {
	stdatomic.add_u64(&g_cold_free_readers, 1)
	if stdatomic.load_u64(&g_cold_closing) > 0 {
		stdatomic.sub_u64(&g_cold_free_readers, 1)
		return false
	}
	return true
}

fn cold_free_read_exit() {
	stdatomic.sub_u64(&g_cold_free_readers, 1)
}

// cold_retire_begin .. cold_retire_end — P7X-FIX (cx-private#2037): around a
// store's swap of a published cold stack (refs or lineage), from the close of
// the old stack's dropped levels until the new stack is in the store's field.
// P7X (CX_2037_ONETAKE / CX_2037_ULMEMO) registers some free readers WITHOUT
// the op-lock (the first touch's peek, the speculation's lineage and refs
// reads: cold_pre_refs, jrn_spec_head_free), so a reader could come in after a
// dropped level's close had finished — no reader to wait for then — and
// before the swap, and read the closed level through the old stack still in
// the field (W2 64 writers, CX_2037_C1=0: SIGSEGV 3 of 3). Between the two no
// reader is admitted (the close count is held) and the ones already inside
// leave first, so a reader registered off the lock finds either the old stack
// with every level open, until it leaves, or the new one.
fn cold_retire_begin() {
	stdatomic.add_u64(&g_cold_closing, 1)
	for stdatomic.load_u64(&g_cold_free_readers) > 0 {
		time.sleep(20 * time.microsecond)
	}
}

fn cold_retire_end() {
	stdatomic.sub_u64(&g_cold_closing, 1)
}

fn (mut im ColdImage) close() {
	// readers off the store's lock leave first (they read for under a
	// millisecond, or wait on the device for a page) — from a mapped image and
	// from one built in memory alike: a mem level's close at its adopt freed
	// its block table under a reader (cx-private#2037 W2, SIGSEGV in ensure)
	stdatomic.add_u64(&g_cold_closing, 1)
	for stdatomic.load_u64(&g_cold_free_readers) > 0 {
		time.sleep(20 * time.microsecond)
	}
	if im.map_len > 0 {
		cold_unmap(im.map_ptr, im.map_len)
		if im.mcount {
			im.mcount = false
			stdatomic.sub_u64(&g_cold_mapped_bytes, int(im.map_len))
		}
		im.map_len = 0
	}
	// LEVERS CEVICT (CX_2037_CEVICT): its blocks leave the cache with it
	if im.cached && !im.view && im.id != 0 && cold_cevict_on() {
		cold_cache_drop_image(im.id)
	}
	if im.fd >= 0 {
		cold_fd_close(im.fd)
		im.fd = -1
		if !im.fdless {
			cold_fd_give()
		}
	}
	if im.tabd != unsafe { nil } {
		unsafe { C.free(im.tabd) }
		im.tabd = unsafe { nil }
	}
	im.fpin_release()
	if im.okp != unsafe { nil } {
		unsafe { free(im.okp) }
		im.okp = unsafe { nil }
	}
	if im.tpg != unsafe { nil } {
		unsafe { free(im.tpg) }
		im.tpg = unsafe { nil }
		im.npg = 0
	}
	im.data = []u8{}
	stdatomic.sub_u64(&g_cold_closing, 1)
}

// renew maps the image afresh over its own mapping (cx-platform-store#26:
// peak RSS bounded by the batch size, not N; store.md §10.1 Memory). A level
// the stack keeps for the rest of the store's life is read by lookups
// throughout it, and its mapping keeps every page they touch, so the resident
// set grows with the levels' age and count. Every adopt — each commit's batch
// — renews each kept image: past the merge cap a key the stack filter cannot
// rule out probes every capped level's own filter, so waiting a second
// between renewals kept every capped level's filter blocks resident (28-98 MB
// at 10,000,000 rows, growing with the level count); renewed at each adopt,
// what stays is what one batch read. The bytes and addresses are the same — a
// reader on another thread reads on, and the blocks' CRC state stays — and
// only the pages read since come back. The adopt calls it under the op-lock,
// so one renewal runs at a time. An image in memory, or a file that no longer
// maps at its size, is left as it is.
// The renewal maps from a descriptor the image opens at its first renewal
// and holds until it closes (cx-platform-store#26: opening the image by its
// path at every commit was 47 `open` of the committing thread's 900 samples
// in the store at 10,000,000 rows), while the process holds fewer than
// cold_fd_max of them; past that it opens, maps and closes as before. The
// descriptor is the file the image mapped — an image file is never rewritten
// under its name — so the renewal no longer depends on the name staying.
fn (mut im ColdImage) renew() {
	if im.map_len == 0 || im.mem {
		return
	}
	if im.fd < 0 && cold_fd_take() {
		if os.file_size(im.path) == u64(im.map_len) {
			im.fd = cold_fd_open(im.path)
			if im.fd >= 0 {
				stdatomic.add_u64(&g_cold_renew_opens, 1)
			}
		}
		if im.fd < 0 {
			cold_fd_give()
		}
	}
	if im.fd >= 0 {
		if cold_fd_size(im.fd) == i64(im.map_len) {
			cold_remap_fd(im.map_ptr, im.map_len, im.fd)
			im.untouch()
		}
		return
	}
	if os.file_size(im.path) != u64(im.map_len) {
		return
	}
	stdatomic.add_u64(&g_cold_renew_opens, 1)
	cold_remap(im.map_ptr, im.map_len, im.path)
	im.untouch()
}

// untouch starts the touched count afresh (a renewal dropped the pages).
fn (mut im ColdImage) untouch() {
	im.touched = 0
	if im.tpg != unsafe { nil } {
		unsafe { vmemset(im.tpg, 0, im.npg) }
	}
}

// walk_view — the image over a mapping of its own for a walk over every
// record (the stack filter's key walk, store.md §10.1 Sizing): walk_end
// unmaps it, so the pages the walk touched leave the process's resident set,
// where the image's own mapping keeps every page it touches for its life.
// The blocks' CRC state is shared (the same bytes); the view holds no
// descriptor of the image's. An image in memory, or a
// file that no longer maps at its size, is walked as it is.
fn (im &ColdImage) walk_view() &ColdImage {
	if im.cached {
		return im.cached_view()
	}
	if im.map_len == 0 || im.mem || os.file_size(im.path) != u64(im.map_len) {
		return unsafe { im }
	}
	data, ptr, mlen := cold_map(im.path, int(im.map_len)) or { return unsafe { im } }
	if mlen == 0 {
		unsafe { data.free() }
		return unsafe { im }
	}
	return &ColdImage{
		path:    im.path
		data:    data
		map_ptr: ptr
		map_len: mlen
		body:    im.body
		tab:     im.tab
		nb:      im.nb
		okp:     im.okp
		bs:      im.bs
	}
}

// cached_view — a cached image's scan view (DESIGN-2037 addendum 4, M1 (C)):
// a merge, a filter build or a whole-level walk reads it through a private
// 2 MiB buffer of blocks (pread, checked against their CRC as the cache
// does) — no mapping, so a scan of a 1 GB level is not 1 GB resident, and
// not the shared cache, so a scan does not evict the write path's blocks.
// walk_end frees the buffer. One thread reads a view.
fn (im &ColdImage) cached_view() &ColdImage {
	mut vn := cold_view_bytes / im.bs
	if vn < 16 {
		vn = 16
	}
	// CX_2037_MHOLD (cx-private#2037 P19X, design-private2037q 19:11): a
	// level under the view's size is viewed through a buffer of its blocks
	// (one slot a block, none to evict), taken at the view's first read
	// (vblock: from the held pool, else malloc'd) — not here
	held := cold_mhold_on()
	if held {
		mut nbk := (im.body + im.bs - 1) / im.bs
		if nbk < im.nb {
			nbk = im.nb
		}
		if nbk < 1 {
			nbk = 1
		}
		if nbk < vn {
			vn = nbk
		}
	}
	mut vbuf := unsafe { &u8(nil) }
	mut vkeys := unsafe { &int(nil) }
	if !held {
		vbuf = unsafe { &u8(C.malloc(usize(vn) * usize(im.bs))) }
		vkeys = unsafe { &int(vcalloc(vn * int(sizeof(int)))) }
		stdatomic.add_u64(&g_cold_view_mallocs, 1)
		stdatomic.add_u64(&g_cold_view_mbytes, vn * im.bs)
	}
	cold_note_view(true)
	return &ColdImage{
		path:   im.path
		fd:     im.fd
		fdless: im.fdless
		cached: true
		view:   true
		id:     im.id
		body:   im.body
		tab:    im.tab
		nb:     im.nb
		okp:    im.okp
		bs:     im.bs
		tabd:   im.tabd
		fsize:  im.fsize
		vbuf:   vbuf
		vkeys:  vkeys
		vn:     vn
		vcap:   vn * im.bs
	}
}

const cold_view_bytes = 2 * 1024 * 1024

#include "@DIR/cold_view_pool.h"

fn C.cx_vpool_take(n usize, cap &usize) voidptr
fn C.cx_vpool_give(p voidptr, c usize) int
fn C.cx_vpool_held_now() i64

// span — [at, at+n) of the image as a byte array that does not own them: in
// place when the image is mapped or in memory; a cached one's (a scan view's
// too) copied into `tmp` (cold_stack_key bytes) when it fits, else the heap
fn (im &ColdImage) span(at int, n int, tmp &u8) []u8 {
	if !im.cached {
		im.ensure(at, n)
		return unsafe { cold_bytes_view(&u8(im.data.data) + at, n) }
	}
	im.crange(at, n)
	if n <= cold_stack_key {
		if n > 0 {
			im.cread(at, n, tmp)
		}
		return unsafe { cold_bytes_view(tmp, n) }
	}
	return im.cbytes(at, n)
}

// cold_stack_key — a cached compare across a block edge reads a key up to
// this long into a stack buffer, not the heap
const cold_stack_key = 512

// vblock — block `b` of a scan view, in its private buffer
fn (im &ColdImage) vblock(b int) &u8 {
	if im.vbuf == unsafe { nil } {
		im.vbuf_take()
	}
	slot := b % im.vn
	p := unsafe { im.vbuf + slot * im.bs }
	if unsafe { im.vkeys[slot] } == b + 1 {
		return p
	}
	bend := if (b + 1) * im.bs < im.body { (b + 1) * im.bs } else { im.body }
	bn := bend - b * im.bs
	stdatomic.add_u64(&g_cold_view_reads, 1)
	if im.cpread(p, bn, i64(b) * i64(im.bs)) != bn {
		unsafe {
			im.vkeys[slot] = 0
		}
		panic('cx store: checkpoint image ${im.path}: block ${b} does not read for a scan — restore the store')
	}
	if cxstore.crc32_ieee(unsafe { cold_bytes_view(p, bn) }) != u32(cold_u32_at(im.tabd, 4 * b)) {
		unsafe {
			im.vkeys[slot] = 0
		}
		panic('cx store: checkpoint image ${im.path} is corrupt (block ${b} fails its CRC-32) — restore the store')
	}
	unsafe {
		im.okp[b] = 1
		im.vkeys[slot] = b + 1
	}
	return p
}

// vbuf_take — CX_2037_MHOLD: a view's buffer at its first read, the
// smallest held one that fits (cold_view_pool.h), else malloc'd at its size
fn (im &ColdImage) vbuf_take() {
	need := usize(im.vn) * usize(im.bs)
	mut cap := usize(0)
	mut p := unsafe { &u8(C.cx_vpool_take(need, &cap)) }
	if p == unsafe { nil } {
		p = unsafe { &u8(C.malloc(need)) }
		cap = need
		stdatomic.add_u64(&g_cold_view_mallocs, 1)
		stdatomic.add_u64(&g_cold_view_mbytes, int(need))
	}
	unsafe {
		mut m := &ColdImage(voidptr(im))
		m.vbuf = p
		m.vcap = int(cap)
		m.vkeys = &int(vcalloc(im.vn * int(sizeof(int))))
	}
}

fn (v &ColdImage) walk_end(im &ColdImage) {
	if voidptr(v) != voidptr(im) && v.map_len > 0 {
		cold_unmap(v.map_ptr, v.map_len)
	}
	if voidptr(v) != voidptr(im) && v.view {
		cold_note_view(false)
	}
	if voidptr(v) != voidptr(im) && v.view && v.vbuf != unsafe { nil } {
		// CX_2037_MHOLD: the buffer goes back to the held pool (freed past
		// its byte cap)
		kept := cold_mhold_on() && C.cx_vpool_give(v.vbuf, usize(v.vcap)) == 1
		unsafe {
			if !kept {
				C.free(v.vbuf)
			}
			if v.vkeys != nil {
				free(v.vkeys)
			}
		}
	}
}

// block_ok checks block `b` once; false = corrupt.
fn (im &ColdImage) block_ok(b int) bool {
	if unsafe { im.okp[b] } == 1 {
		return true
	}
	if im.cached {
		return im.cblock_ok(b)
	}
	lo := b * im.bs
	hi := if lo + im.bs < im.body { lo + im.bs } else { im.body }
	if cxstore.crc32_ieee(im.data[lo..hi]) != u32(cold_u32(im.data, im.tab + 4 * b)) {
		return false
	}
	unsafe {
		im.okp[b] = 1
	}
	return true
}

// crange checks that [off, off+n) lies in the body (a cached image's blocks
// are checked as the cache reads them).
@[inline]
fn (im &ColdImage) crange(off int, n int) {
	if off < 0 || n < 0 || off + n > im.body {
		panic('cx store: checkpoint image ${im.path}: read [${off}, +${n}) outside its body (${im.body}) — the image is corrupt; restore the store')
	}
}

// ensure checks every block [off, off+n) touches (a cached image: only that
// the range lies in its body — its blocks are checked as the cache reads them).
fn (im &ColdImage) ensure(off int, n int) {
	if im.cached {
		im.crange(off, n)
		return
	}
	if off < 0 || n < 0 || off + n > im.body {
		panic('cx store: checkpoint image ${im.path}: read [${off}, +${n}) outside its body (${im.body}) — the image is corrupt; restore the store')
	}
	last := if n > 0 { (off + n - 1) / im.bs } else { off / im.bs }
	// the distinct pages this read touches first since the renewal, counted
	// toward it (cold_renew_due). Readers on other threads mark and add
	// without a lock: the count is a hint, and a lost add delays a renewal
	// by a batch at most.
	if im.tpg != unsafe { nil } {
		p1 := if n > 0 { (off + n - 1) / cold_page } else { off / cold_page }
		for p in off / cold_page .. p1 + 1 {
			if p < im.npg && unsafe { im.tpg[p] } == 0 {
				unsafe {
					im.tpg[p] = 1
					mut w := &ColdImage(voidptr(im))
					w.touched += cold_page
				}
			}
		}
	}
	for b in off / im.bs .. last + 1 {
		if !im.block_ok(b) {
			panic('cx store: checkpoint image ${im.path} is corrupt (block ${b} fails its CRC-32) — restore the store')
		}
	}
}

fn (im &ColdImage) u8_at(off int) u8 {
	if im.cached {
		im.crange(off, 1)
		return u8(im.cword(off, 1))
	}
	im.ensure(off, 1)
	return im.data[off]
}

fn (im &ColdImage) u16(off int) int {
	if im.cached {
		im.crange(off, 2)
		return int(im.cword(off, 2))
	}
	im.ensure(off, 2)
	return cold_u16(im.data, off)
}

fn (im &ColdImage) u32(off int) int {
	if im.cached {
		im.crange(off, 4)
		return int(u32(im.cword(off, 4)))
	}
	im.ensure(off, 4)
	return cold_u32(im.data, off)
}

fn (im &ColdImage) u64(off int) i64 {
	if im.cached {
		im.crange(off, 8)
		return i64(im.cword(off, 8))
	}
	im.ensure(off, 8)
	return cold_u64(im.data, off)
}

fn (im &ColdImage) text(off int, n int) string {
	if im.cached {
		im.crange(off, n)
		return im.cbytes(off, n).bytestr()
	}
	im.ensure(off, n)
	return im.data[off..off + n].bytestr()
}

fn (im &ColdImage) raw(off int, n int) []u8 {
	if im.cached {
		im.crange(off, n)
		return im.cbytes(off, n)
	}
	im.ensure(off, n)
	return im.data[off..off + n].clone()
}

fn (im &ColdImage) cmp(off int, n int, s string) int {
	if im.cached {
		im.crange(off, n)
		if p := im.cspan(off, n) {
			return cold_cmp(unsafe { cold_bytes_view(p, n) }, 0, n, s)
		}
		// across a block edge: through a stack buffer (a key is short)
		if n <= cold_stack_key {
			mut kb := [cold_stack_key]u8{}
			im.cread(off, n, &kb[0])
			return cold_cmp(unsafe { cold_bytes_view(&kb[0], n) }, 0, n, s)
		}
		return cold_cmp(im.cbytes(off, n), 0, n, s)
	}
	im.ensure(off, n)
	return cold_cmp(im.data, off, n, s)
}

// address_cmp compares the sha2-256 address the 32 bytes at `off` name with
// `s`, in the order of the address text (CXREFS05 / CXLIN002 digest fields).
fn (im &ColdImage) address_cmp(off int, s string) int {
	if im.cached {
		im.crange(off, 32)
		if p := im.cspan(off, 32) {
			return cxstore.address_cmp(unsafe { cold_bytes_view(p, 32) }, 0, s)
		}
		mut kb := [32]u8{}
		im.cread(off, 32, &kb[0])
		return cxstore.address_cmp(unsafe { cold_bytes_view(&kb[0], 32) }, 0, s)
	}
	im.ensure(off, 32)
	return cxstore.address_cmp(im.data, off, s)
}

// digest_cmp compares the 32 bytes at `off` with the digest `d` (memcmp order).
fn (im &ColdImage) digest_cmp(off int, d []u8) int {
	if im.cached {
		im.crange(off, 32)
		mut kb := [32]u8{}
		x := if p := im.cspan(off, 32) {
			unsafe { cold_bytes_view(p, 32) }
		} else {
			im.cread(off, 32, &kb[0])
			unsafe { cold_bytes_view(&kb[0], 32) }
		}
		for i in 0 .. 32 {
			if x[i] != d[i] {
				return if x[i] < d[i] { -1 } else { 1 }
			}
		}
		return 0
	}
	im.ensure(off, 32)
	for i in 0 .. 32 {
		a := im.data[off + i]
		b := d[i]
		if a != b {
			return if a < b { -1 } else { 1 }
		}
	}
	return 0
}

// address answers the sha2-256 address the 32 bytes at `off` name.
fn (im &ColdImage) address(off int) string {
	if im.cached {
		im.crange(off, 32)
		return cxstore.address_of_digest(im.cbytes(off, 32), 0)
	}
	im.ensure(off, 32)
	return cxstore.address_of_digest(im.data, off)
}
