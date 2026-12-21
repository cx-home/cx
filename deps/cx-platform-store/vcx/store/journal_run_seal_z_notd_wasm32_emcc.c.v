@[has_globals]
module store

import sync
import sync.stdatomic

// journal_run_seal_z_notd_wasm32_emcc.c.v — the run blob's block compressor (cx-platform-store#151
// P9 jrn-seal-stream).
//
// The seal compressed each run body with compress.zlib, V's deflate at its best
// level: 772 of the seal's 1,216 samples (pjrn-p3d j10s, 12,000 appends, file://),
// about 2.2 us a frame, over a whole body held in memory. The seal now streams
// the body through miniz (V's vendored C deflate, thirdparty/zip) with 6
// dictionary probes and greedy parsing, in chunks, so no whole body is ever
// held: ~0.8 us and ~13 K instructions a 169 B frame (pjrn-p9s m6), and a
// smaller stream than V's best on journal frames.
// The output is still a zlib stream (RFC 1950): jrun_blob_decode reads it with
// compress.zlib exactly as it reads every blob written before.
#flag -I @VEXEROOT/thirdparty/zip
#define MINIZ_NO_ZLIB_COMPATIBLE_NAMES
#include "miniz.h"

// the calling thread's retired instructions and cycles (macOS libsystem_kernel)
@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

// jrun_instructions — the instructions THIS thread has retired (macOS; 0
// elsewhere): the seal's READ. A process count (proc_pid_rusage) also counts
// the store's background seal and fold and the collector's markers.
fn jrun_instructions() u64 {
	$if macos {
		mut c := [2]u64{}
		if C.thread_selfcounts(1, &c[0], usize(16)) == 0 {
			return c[0]
		}
	}
	return 0
}

@[typedef]
struct C.tdefl_compressor {}

fn C.tdefl_compressor_alloc() &C.tdefl_compressor
fn C.tdefl_compressor_free(d &C.tdefl_compressor)
fn C.tdefl_init(d &C.tdefl_compressor, put voidptr, user voidptr, flags int) int
fn C.tdefl_compress_buffer(d &C.tdefl_compressor, buf voidptr, n usize, flush int) int

// tdefl flags: TDEFL_WRITE_ZLIB_HEADER | TDEFL_GREEDY_PARSING_FLAG | 6 probes
// (miniz's level 2)
const jrun_z_flags = 0x01000 | 0x04000 | 6
const jrun_z_no_flush = 0
const jrun_z_finish = 4
const jrun_z_okay = 0
const jrun_z_done = 1

// JrunZ — one compressor (C heap, ~300 KB, kept from seal to seal) and the blob it
// is writing
@[heap]
struct JrunZ {
mut:
	d    &C.tdefl_compressor = unsafe { nil }
	out  []u8
	bad  bool
	safe bool // in jrun_z_compress's GC-safe region
}

// jrun_z_put — miniz's output callback: the bytes onto the blob. Inside the GC-safe
// region (z.safe) a push that would outgrow the blob's capacity leaves the region for the
// growth (an allocation, and a new pointer stored in z.out) and enters it again after
// (https://github.com/cx-home/v/issues/125 P4); a push within the capacity copies bytes only.
fn jrun_z_put(buf voidptr, n int, user voidptr) int {
	mut z := unsafe { &JrunZ(user) }
	if z.safe && z.out.len + n > z.out.cap {
		gc_safe_region_exit()
		unsafe { z.out.push_many(buf, n) }
		gc_safe_region_enter()
		return 1
	}
	unsafe { z.out.push_many(buf, n) }
	return 1
}

// jrun_z_compress — miniz's deflate over `n` bytes at `buf`, in a GC-safe region
// (https://github.com/cx-home/v/issues/125 P4, JUDGE-125 (9)): 744 of the 768,000 row's 931
// forced suspends found the background seal worker inside this call (tdefl_compress_*,
// mz_adler32), C code that never reaches the collector's poll. The region's contract
// holds: the compressor and its tables are on the C heap (miniz's MZ_MALLOC is libc
// malloc, made by tdefl_compressor_alloc in jrun_z_new, outside the region); the call reads
// the body's bytes and writes the blob's bytes through jrun_z_put, which leaves the region
// for a growth; no GC pointer is stored inside it.
fn jrun_z_compress(mut z JrunZ, buf voidptr, n usize, flush int) int {
	z.safe = true
	gc_safe_region_enter()
	r := C.tdefl_compress_buffer(z.d, buf, n, flush)
	gc_safe_region_exit()
	z.safe = false
	return r
}

// jrun_z_keep — the compressor states kept for the next seal (a store's background seal and
// its foreground one never run at once; two stores' may). cx-platform-store#224 S2: a background
// seal's pool holds one a thread (jrun_pool_max), and the foreground seal one
const jrun_z_keep = jrun_pool_max + 1

const g_jrun_z_lock = &sync.Mutex(sync.new_mutex())

__global (
	// https://github.com/cx-home/v/issues/125 V7: the idle compressor states (C heap; under
	// g_jrun_z_lock): a seal takes one and gives it back, 319 KB not made anew each time
	g_jrun_z_idle  [4]voidptr
	g_jrun_z_nidle = int(0)
)

// jrun_z_new — a compressor: a kept state, or one made. tdefl_init (begin) starts a kept
// state as it does between the blobs of one seal: the same body gives the same bytes
fn jrun_z_new() &JrunZ {
	mut l := unsafe { g_jrun_z_lock }
	mut d := voidptr(0)
	l.@lock()
	if g_jrun_z_nidle > 0 {
		g_jrun_z_nidle--
		d = g_jrun_z_idle[g_jrun_z_nidle]
		g_jrun_z_idle[g_jrun_z_nidle] = voidptr(0)
	}
	l.unlock()
	if d == voidptr(0) {
		stdatomic.add_u64(&g_jrun_z_made, 1)
		d = voidptr(C.tdefl_compressor_alloc())
	}
	return &JrunZ{
		d: unsafe { &C.tdefl_compressor(d) }
	}
}

// begin — a new blob: the run blob's magic and form, then the zlib stream;
// `cap` the bytes it reserves
fn (mut z JrunZ) begin(cap int) {
	z.out = []u8{cap: cap}
	z.out << jrun_blob_magic.bytes()
	z.out << jrun_form_zlib
	z.bad = z.d == unsafe { nil }
		|| C.tdefl_init(z.d, voidptr(jrun_z_put), voidptr(z), jrun_z_flags) != jrun_z_okay
}

// feed — body bytes into the stream
fn (mut z JrunZ) feed(b []u8) {
	if z.bad || b.len == 0 {
		return
	}
	if jrun_z_compress(mut z, b.data, usize(b.len), jrun_z_no_flush) != jrun_z_okay {
		z.bad = true
	}
}

// end — the blob (its bytes handed over: the next begin makes a new buffer)
fn (mut z JrunZ) end(rest []u8) !string {
	if !z.bad {
		if jrun_z_compress(mut z, rest.data, usize(rest.len), jrun_z_finish) != jrun_z_done {
			z.bad = true
		}
	}
	if z.bad {
		return error('journal run seal: the run object did not compress')
	}
	blob := unsafe { tos(z.out.data, z.out.len) }
	z.out = []u8{}
	return blob
}

fn (mut z JrunZ) free() {
	if z.d == unsafe { nil } {
		return
	}
	mut l := unsafe { g_jrun_z_lock }
	l.@lock()
	kept := g_jrun_z_nidle < jrun_z_keep
	if kept {
		g_jrun_z_idle[g_jrun_z_nidle] = voidptr(z.d)
		g_jrun_z_nidle++
	}
	l.unlock()
	if !kept {
		C.tdefl_compressor_free(z.d)
	}
	z.d = unsafe { nil }
}

fn C.tinfl_decompress_mem_to_mem(out voidptr, out_len usize, src voidptr, src_len usize, flags int) usize
fn C.tinfl_decompress_mem_to_callback(src voidptr, src_len &usize, put voidptr, user voidptr, flags int) int

// tinfl flags: TINFL_FLAG_PARSE_ZLIB_HEADER | TINFL_FLAG_COMPUTE_ADLER32 (the stream's
// adler-32 is checked, as compress.zlib checked it)
const jrun_inflate_flags = 1 | 8

fn jrun_inflate_count(buf voidptr, n int, user voidptr) int {
	mut total := unsafe { &int(user) }
	unsafe {
		*total += n
	}
	return 1
}

// jrun_inflate — the body a zlib stream of `n` bytes at `src` holds, in a buffer of
// exactly its size (cx-platform-store#189: compress.zlib grew its output from empty by
// doubling, about twice the body in all, after a copy of the stream). The body is counted
// first (miniz's 32 KB window on the C heap, no body held; a bad stream refuses there),
// then inflated into its buffer: two inflates of a run, about 1-2 ms for 4,096 frames.
fn jrun_inflate(src &u8, n int) ![]u8 {
	mut out := []u8{}
	jrun_inflate_into(src, n, mut out)!
	return out
}

// jrun_inflate_into — jrun_inflate into `out`, whose storage is used again when the body fits it
fn jrun_inflate_into(src &u8, n int, mut out []u8) ! {
	mut total := 0
	mut inl := usize(n)
	if C.tinfl_decompress_mem_to_callback(src, &inl, voidptr(jrun_inflate_count), voidptr(&total),
		jrun_inflate_flags) != 1 || inl != usize(n) {
		// a stream that does not end with the blob refuses (compress.zlib's trailing-data
		// refusal): `inl` comes back as the bytes the stream used
		return error('journal run: the run object did not inflate')
	}
	if total > out.cap {
		out = []u8{len: total}
	}
	unsafe {
		out.len = total
	}
	if total == 0 {
		return
	}
	got := C.tinfl_decompress_mem_to_mem(out.data, usize(total), src, usize(n), jrun_inflate_flags)
	if got != usize(total) {
		return error('journal run: the run object did not inflate')
	}
}
