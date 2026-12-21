// native_dispatch_size_test.v — https://github.com/cx-home/cx-core-code/issues/268 (a built program's idle memory at
// parity with the Go twin, 5 %): the builtin dispatchers a built program enters keep only the arms it calls resident.
//
// invoke_builtin and the strings / math / io stdlib builtins answer a builtin by its name: a `match name` whose arms
// held their bodies in line, 30-54 KB of code each. Every built program of the table calls a few of them at its
// start (argv, to-int, format, write-file, sqrt), and the compiler lays each name's compare beside its arm's body, so
// reaching an arm reads the function from its head to that arm: its pages are resident end to end. Taken out of the
// kit's order (cli.order) the fifteen largest such functions cost the n-body OUT 12 more code pages, k-nucleotide 12,
// spectral-norm 9 (box-2 arm64, kit of native-268/constfold-r3 d9d37fa6; STREAMS/state/measure/bin/native-268/exp39).
// Each arm of more than three lines is its own @[noinline] function now: the dispatcher is its compares and calls,
// and the order names the arms a training run enters (make cli-order), so the arms no program calls lie past the
// ordered front.
//
// Mach-O only (the kit's archive, read with nm).
module main

import os
import testenv

const dispatchers = ['_code__invoke_builtin', '_code__strings_stdlib_builtin', '_code__math_stdlib_builtin',
	'_code__io_stdlib_builtin']

// the in-line forms were 30,656-53,632 bytes; out of line, 6,464 (invoke_builtin), 11,456 (io), 12,992 (strings) and
// 20,480 (math: its exact-family carve-outs before the match stay in line) — a pair of 16 KB pages at most (arm64).
// x86_64 code is larger: the same core (efbe7f472) and V (5679b15117) read 7,104 / 14,336 / 15,808 / 27,840 bytes on
// box-d3 against 6,464 / 11,200 / 12,544 / 20,224 on box-2 arm64, every arm its own function on both
// (https://github.com/cx-home/cx-core-code/issues/322); in line, x86_64 is larger still (strings at arm64's x86 ratio,
// 1.26, ~38,600).
const dispatcher_max_bytes = $if amd64 { 32768 } $else { 24576 }

fn test_the_builtin_dispatchers_hold_no_arm_bodies() {
	$if !macos {
		println('skip: the sizes are read from the Mach-O kit')
		return
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit', 'libcx-cli.a')
	if !os.exists(kit) {
		println('skip: no ${kit} (make build-vcx-kit)')
		return
	}
	r := os.execute('nm -n ${os.quoted_path(kit)}')
	assert r.exit_code == 0, 'nm ${kit}: ${r.output}'
	// a function's size: the next symbol of its member's text, by address (nm -n lists each member in turn)
	mut sizes := map[string]u64{}
	mut prev := ''
	mut prev_at := u64(0)
	for line in r.output.split_into_lines() {
		f := line.fields()
		if f.len != 3 || f[1] !in ['t', 'T', 's', 'S'] {
			prev = ''
			continue
		}
		at := f[0].parse_uint(16, 64) or { continue }
		if prev != '' && at > prev_at {
			sizes[prev] = at - prev_at
		}
		prev = if f[1] in ['t', 'T'] { f[2] } else { '' }
		prev_at = at
	}
	for want in dispatchers {
		size := sizes[want] or { panic('${kit} has no ${want}') }
		assert size <= dispatcher_max_bytes, '${want} is ${size} bytes in the kit (at most ${dispatcher_max_bytes}): its arms\' bodies are in line again, and a built program that calls one of its builtins keeps all of it resident (https://github.com/cx-home/cx-core-code/issues/268)'
	}
}
