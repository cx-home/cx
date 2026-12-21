module main

import os

// native_try_frame_test.v — cx-private#2068: every ready call's native code
// runs under native_try_x's frame. The native unit records (the record take,
// the record identity, the record line) were written into native_try_x
// itself, and their locals grew its frame from 0xbd0 to 0xf50 bytes on
// macOS arm64; n-body's 500,000 steps built native read about 20 % slower
// per step (260 ms against 212 ms), the generated units and their machine
// code byte-identical. Moving that block into native_unit_of (noinline) gave
// the frame back (0xbc0) and the time with it (211 ms against 212 ms).
//
// Two guards: the block stays out of native_try_x (any platform), and, where
// the kit's object and an objdump are at hand (macOS arm64), native_try_x's
// frame stays within frame_bar bytes — a growth past it is measured on
// n-body native before the bar moves.

const frame_bar = 0xc00

fn backend_src() string {
	return os.read_file(os.join_path(@VMODROOT, 'code', 'native_backend_notd_wasm32_emcc.v')) or {
		panic(err)
	}
}

// fn_body answers the text of `fn <name>(` up to its closing brace at the
// start of a line.
fn fn_body(src string, name string) string {
	at := src.index('\nfn ${name}(') or { return '' }
	end := src.index_after('\n}\n', at) or { return '' }
	return src[at..end]
}

fn test_the_unit_block_stays_out_of_native_try_x() {
	src := backend_src()
	body := fn_body(src, 'native_try_x')
	assert body.len > 0, 'native_try_x not found'
	for call in ['native_rec_take(', 'native_rec_id(', 'native_rec_line(', 'native_rec_note(',
		'native_gen_call('] {
		assert !body.contains(call), 'native_try_x calls ${call}) itself: its frame grows under every ready call (cx-private#2068) — keep it in native_unit_of'
	}
	// the sign path (the signature, the unit, the frees) is native_try_sign's,
	// which calls native_unit_of: neither is inlined, so none of their locals
	// sit under a ready call (cx-private#2181: the sign path in native_try_x
	// read 0xc40 on box-2's clang)
	assert body.contains('native_try_sign('), 'native_try_x no longer calls native_try_sign'
	assert !body.contains('native_unit_of('), "native_try_x calls native_unit_of itself: the sign path is native_try_sign's"
	sign := fn_body(src, 'native_try_sign')
	assert sign.contains('native_unit_of('), 'native_try_sign no longer calls native_unit_of'
	for name in ['native_try_sign', 'native_unit_of'] {
		at := src.index('\nfn ${name}(') or { -1 }
		assert at > 0, '${name} not found'
		assert src[..at].ends_with('@[noinline]'), '${name} is not @[noinline]: inlined, its locals are native_try_x frame again'
	}
}

// frame_bytes answers the stack native_try_x's prologue reserves: the
// pre-indexed save (`stp …, [sp, #-N]!`) plus every `sub sp, sp, #M[, lsl #12]`
// before the first branch.
fn frame_bytes(dis string) int {
	mut n := 0
	for l in dis.split_into_lines() {
		t := l.trim_space()
		if t.contains('\tb') && !t.contains('\tbti') && n > 0 {
			break
		}
		if t.contains('[sp, #-') && t.ends_with(']!') {
			n += int(t.all_after('[sp, #-').all_before(']').parse_int(0, 64) or { 0 })
		} else if t.contains('sub\tsp, sp, #') {
			mut v := int(t.all_after('sub\tsp, sp, #').all_before(',').parse_int(0, 64) or { 0 })
			if t.contains('lsl #12') {
				v <<= 12
			}
			n += v
		}
	}
	return n
}

fn test_native_try_x_frame_stays_within_the_bar() {
	$if !(macos && arm64) {
		eprintln('SKIP frame: macOS arm64 only (the frame read is arm64 disassembly)')
		return
	}
	obj := os.join_path(@VMODROOT, 'target', 'native-kit', 'obj', '1.o')
	if !os.is_file(obj) {
		eprintln('SKIP frame: no kit object at ${obj} (make build-vcx-kit)')
		return
	}
	od := os.find_abs_path_of_executable('objdump') or { '' }
	if od == '' {
		eprintln('SKIP frame: no objdump on PATH')
		return
	}
	r := os.execute('${os.quoted_path(od)} -d --no-show-raw-insn --disassemble-symbols=_code__native_try_x ${os.quoted_path(obj)}')
	assert r.exit_code == 0, r.output
	dis := r.output.all_after('<_code__native_try_x>:')
	assert dis.len < r.output.len, 'no native_try_x in ${obj}'
	got := frame_bytes(dis.split_into_lines()#[..40].join('\n'))
	assert got > 0, 'no frame read: ${dis#[..600]}'
	assert got <= frame_bar, 'native_try_x frame 0x${got:x} over the bar 0x${frame_bar:x}: it sits under every ready call (cx-private#2068, n-body native 20 % slower at 0xf50) — move the new locals out of it or measure n-body native first'
}
