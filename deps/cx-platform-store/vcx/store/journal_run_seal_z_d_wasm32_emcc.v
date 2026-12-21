module store

import compress.zlib

// journal_run_seal_z_d_wasm32_emcc.v — the run blob's block compressor on the
// wasm build (-d wasm32_emcc; the playground's libcx).
//
// The native seal streams each run body through miniz's tdefl
// (journal_run_seal_z_notd_wasm32_emcc.c.v). The wasm build resolves
// `#include "miniz.h"` to cx-core-code's scripts/wasm/stubs/miniz.h, which
// declares only the three entry points compress.c.v binds — no tdefl
// compressor type — so that file does not compile under emcc (TRAIN 473's
// test-playground-mermaid red). Here the same JrunZ surface buffers the body
// and compresses it once with compress.zlib at `end`; under the stub that call
// fails and jrun_blob_encode stores the run raw (jrun_form_raw), which every
// reader decodes. The playground never seals a run; this keeps the link whole.

// jrun_instructions — no thread counter on wasm: 0
fn jrun_instructions() u64 {
	return 0
}

// JrunZ — the blob being written: its header, then the body bytes until `end`
@[heap]
struct JrunZ {
mut:
	out []u8
	bad bool
}

fn jrun_z_new() &JrunZ {
	return &JrunZ{}
}

// begin — a new blob; `cap` the body bytes it reserves
fn (mut z JrunZ) begin(cap int) {
	z.out = []u8{cap: cap}
	z.bad = false
}

// feed — body bytes into the blob
fn (mut z JrunZ) feed(b []u8) {
	if b.len > 0 {
		z.out << b
	}
}

// end — the blob: magic, form, the zlib stream of the whole body
fn (mut z JrunZ) end(rest []u8) !string {
	z.out << rest
	body := z.out
	z.out = []u8{}
	packed := zlib.compress(body) or {
		return error('journal run seal: the run object did not compress')
	}
	mut blob := []u8{cap: jrun_blob_magic.len + 1 + packed.len}
	blob << jrun_blob_magic.bytes()
	blob << jrun_form_zlib
	blob << packed
	return blob.bytestr()
}

fn (mut z JrunZ) free() {
}

// jrun_inflate — the body a zlib stream of `n` bytes at `src` holds (wasm: compress.zlib;
// the native build inflates into a reserved buffer, journal_run_seal_z_notd_wasm32_emcc.c.v)
fn jrun_inflate(src &u8, n int) ![]u8 {
	return zlib.decompress(unsafe { src.vbytes(n) })
}

// jrun_inflate_into — jrun_inflate into `out`
fn jrun_inflate_into(src &u8, n int, mut out []u8) ! {
	out = jrun_inflate(src, n)!
}
