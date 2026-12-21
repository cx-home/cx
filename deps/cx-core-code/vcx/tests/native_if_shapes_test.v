module main

import os
import testenv

// native_if_shapes_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// an [?if] whose two branches answer records of unequal shapes is native code.
// A def that calls one def with a native value in one branch and an opaque one
// in the other — `[$part $out 0 $text '']` beside `[$part $out $r.rem $text
// $r.pending]`, `$r.pending` a read of the map the def's own call answered —
// answered a record whose `pending` is a string in one branch and opaque in
// the other, and the native generator refused the def whole ('refused … at
// if_'): reverse-complement's letters/4 as cx-examples main ports it ran on
// the compiled tree, about 650 KB of the built program's idle memory (box-2
// arm64: 5,968 KB with letters native against 6,624). The generator now
// carries both answers opaque, each native one through an 'id' host site in
// its branch. walk/4 below is that def in small: `cx build --native` links it,
// the executable (CX_NATIVE_TRACE=1) declines nothing from a refused record and
// generates nothing, and answers as the walker on inputs that end in the first
// chunk, at a '>' and after six chunks. CX_NATIVE_IF_OPQ=0 at the build refuses
// the def as before ('rec refused walk/4' in the executable's trace).

const ifs_src = r"[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/bytes' as=bytes]
[?def part impure ($out $rem $text $pending)
  [?let [= $_ [$io:write-string $out $text]] {rem: [+ $rem [$str:length $text]], pending: $pending}]]
[?def walk impure ($in $out $size $text)
  [?if [> [$str:count $text '>'] 0]
    [then [$part $out 0 [$str:slice $text 1 2] [$str:slice $text 3 [$str:length $text]]]]
    [else [?let [= $next [$bytes:to-string-utf8 [$io:read-bytes $in $size]]]
            [?if [= [$str:length $next] 0]
              [then [$part $out 0 $text '']]
              [else [?let [= $r [$walk $in $out $size $next]]
                      [$part $out $r.rem $text $r.pending]]]]]]]]
[?do [?let [= $in [$io:open '/dev/stdin' 'r']] [= $out [$io:open '/dev/stdout' 'w']]
           [= $r [$walk $in $out 4 'ab']]
           [= $t [$io:write-string $out [?str ' {$r.rem} [{$r.pending}]']]]
       [$io:close $out]]
     [$env:exit 0]]
"

fn ifs_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn ifs_in(dir string, cmd string) os.Result {
	return os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${cmd}')
}

fn test_an_if_of_two_record_shapes_is_native() {
	if !ifs_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-native-if-shapes-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), ifs_src) or { panic(err) }
	inputs := {
		'in1.txt': 'abcdefgh>ijkl\n'
		'in2.txt': 'abcdefghijklmnopqrstuvw\n'
		'in3.txt': ''
	}
	for f, text in inputs {
		os.write_file(os.join_path(dir, f), text) or { panic(err) }
	}
	b := ifs_in(dir, '${os.quoted_path(cx)} build --native --allow-all p.cx -o p < in2.txt 2>&1')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	for f, _ in inputs {
		r := ifs_in(dir, 'CX_NATIVE_TRACE=1 ./p < ${f} 2>trace-${f}')
		tr := os.read_file(os.join_path(dir, 'trace-${f}')) or { '' }
		assert r.exit_code == 0, 'the executable runs on ${f}: ${r.output} ${tr}'
		bad := tr.split_into_lines().filter(it.contains('refused') || it.starts_with('cx-native: gen '))
		assert bad.len == 0, 'the executable refused or generated a unit on ${f}: ${bad.join(' | ')}'
		w := ifs_in(dir, '${os.quoted_path(cx)} --allow-all p.cx < ${f}')
		assert w.exit_code == 0, 'the source run on ${f}: ${w.output}'
		assert r.output == w.output, 'the executable answers as the walker on ${f}: ${r.output} vs ${w.output}'
		i := ifs_in(dir, 'CX_NATIVE=0 ./p < ${f}')
		assert i.output == w.output, 'the executable with the native tier off answers the same on ${f}'
	}
	// the A/B arm: the def is refused as before
	off := ifs_in(dir, 'CX_NATIVE_IF_OPQ=0 ${os.quoted_path(cx)} build --native --allow-all p.cx -o q < in2.txt 2>&1')
	assert off.exit_code == 0, 'the program builds --native under CX_NATIVE_IF_OPQ=0: ${off.output}'
	qt := ifs_in(dir, 'CX_NATIVE_IF_OPQ=0 CX_NATIVE_TRACE=1 ./q < in2.txt 2>&1 >/dev/null')
	assert qt.output.contains('refused walk/4'), 'CX_NATIVE_IF_OPQ=0 refuses walk/4 as before: ${qt.output}'
	for f, _ in inputs {
		w := ifs_in(dir, '${os.quoted_path(cx)} --allow-all p.cx < ${f}')
		q := ifs_in(dir, './q < ${f}')
		assert q.output == w.output, 'the executable built under CX_NATIVE_IF_OPQ=0 answers as the walker on ${f}'
	}
}
