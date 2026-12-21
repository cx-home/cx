module main

import os

// native_host_frame_test.v — cx-private#2119 (native_given_drop_test): every
// host call of native code runs native_host_call_x, and its frame was 0xe10
// bytes on macOS arm64 (six register pairs + sub sp 0xda0), most of it the
// locals of paths a host call takes one of (the held err answer, the knode
// splice / seq, the closure call, the stdlib builtin). Clang colours those
// locals into shared slots, and a slot the taken path never writes keeps the
// word a dead deeper frame left there: on the stack the frame fix 436434b09
// gave, one such slot (fp-2504) held the last section's group text through a
// collection (-d vgc_rootdiag, box-p p7e/gd7.rc), native marked 39 MB against
// the base's 34. The paths now run out of line (noinline helpers), so the hot
// frame holds its register saves and the locals it writes; this bar catches a
// change that regrows it as a frame red here, not as a lottery in another test.

const host_frame_bar = 0x400

// frame_bytes answers the stack a function's prologue reserves: the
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

// host_frame answers NAME's frame in the kit's code, -1 where the read cannot be
// made (not macOS arm64, no kit object, no objdump: said on stderr)
fn host_frame(name string) int {
	$if !(macos && arm64) {
		eprintln('SKIP frame: macOS arm64 only (the frame read is arm64 disassembly)')
		return -1
	}
	obj := os.join_path(@VMODROOT, 'target', 'native-kit', 'obj', '1.o')
	if !os.is_file(obj) {
		eprintln('SKIP frame: no kit object at ${obj} (make build-vcx-kit)')
		return -1
	}
	od := os.find_abs_path_of_executable('objdump') or { '' }
	if od == '' {
		eprintln('SKIP frame: no objdump on PATH')
		return -1
	}
	args := '-d --no-show-raw-insn --disassemble-symbols=_code__${name}'
	r := os.execute('${os.quoted_path(od)} ${args} ${os.quoted_path(obj)}')
	assert r.exit_code == 0, r.output
	dis := r.output.all_after('<_code__${name}>:')
	assert dis.len < r.output.len, 'no ${name} in ${obj}'
	got := frame_bytes(dis.split_into_lines()#[..40].join('\n'))
	assert got > 0, 'no frame read: ${dis#[..600]}'
	println('${name} frame 0x${got:x} (bar 0x${host_frame_bar:x})')
	return got
}

fn test_native_host_call_x_frame_stays_within_the_bar() {
	got := host_frame('native_host_call_x')
	if got < 0 {
		return
	}
	assert got <= host_frame_bar, 'native_host_call_x frame 0x${got:x} over the bar 0x${host_frame_bar:x}: its colored slots outlive the paths that write them, and a stale one keeps a forgotten text for the conservative scan (cx-private#2119 native_given_drop_test) — move the new locals into the path\'s noinline helper'
}

// The same bar for the two paths that stay on the stack while a def or a host
// function runs under them — the closure call and the 'eff' site. With the list
// cuts native_host_closure's frame was 0x4c0 (six pairs + sub sp 0x460): the
// spliced-rows concat's locals beside the call's own, and one slot no taken
// path wrote (fp-640; native_host_eff's 0x470 frame over the same address at
// the last cycle) kept the current section's group text, a text the chain had
// dropped, through three collections — native marked 26 32 44 MB against 24 29
// 39 without the cuts (-d vgc_rootdiag, box-p p6f/gd2.rc). Each path of the two
// runs out of line now, so neither frame has a region its call does not write.
fn test_native_host_closure_frame_stays_within_the_bar() {
	got := host_frame('native_host_closure')
	if got < 0 {
		return
	}
	assert got <= host_frame_bar, 'native_host_closure frame 0x${got:x} over the bar 0x${host_frame_bar:x}: a slot its taken path never writes keeps a dropped text for the conservative scan (cx-private#2119 native_given_drop_test) — move the new locals into a noinline helper of their path'
}

fn test_native_host_eff_frame_stays_within_the_bar() {
	got := host_frame('native_host_eff')
	if got < 0 {
		return
	}
	assert got <= host_frame_bar, 'native_host_eff frame 0x${got:x} over the bar 0x${host_frame_bar:x}: a slot its taken path never writes keeps a dropped text for the conservative scan (cx-private#2119 native_given_drop_test) — move the new locals into a noinline helper of their path'
}
