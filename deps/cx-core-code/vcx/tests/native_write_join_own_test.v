module main

import os
import testenv

// native_write_join_own_test.v — https://github.com/cx-home/cx-private/issues/2052
// (reverse-complement's peak): a write of joined chunks written in place —
// `[$io:write-string OUT [$str:join [$str:chunks <the translate over reverse over replace, or a
// slice of it> K] SEP]]` — owns the texts it reads and keeps their blocks for the next write
// (fused_write_join.v, walker_write_join_own_test). That was the walker's call alone: a def
// that holds the write and builds native made the translated text, the slice, the pieces and
// the joined text at four host sites, each a new text of the chunk's size, and the write kept
// nothing — reverse-complement's `lines` builds native since an [?if] whose arms answer
// different shapes is carried (cx-core-code#268), and the port's peak went back over Go's
// (in25m on box-2: 176 MB against 148 on the walker's call, Go 166).
//
// The guards, on an executable `cx build --native --native-only` links (every def native) run
// under CX_NATIVE_STRICT=1: (1) the recursion — 40 levels of a 1 MiB chunk, each written on
// the way back — keeps its blocks at every write and makes both texts of every level after the
// first in kept ones (the line under CX_WRITE_JOIN_TRACE); (2) the file written is the
// walker's byte for byte, with the fused write on and off (CX_WRITE_JOIN_OWN=0), for the
// recursion and for operands the fused texts leave to the calls' own path (bounds outside the
// text, an empty text, a text that is not ASCII).

const line60 = 'ACGTTGCAACGGTTAACCGGTTAAACCCGGGTTTAAACCCGGGTTTACGTACGTACGTAC'

const prog = '[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/env\' as=env]
[; the write as reverse-complement\'s port writes it: a slice of the complement, cut at 60 ]
[?def put impure (\$out \$mine \$from \$len)
  [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:slice [\$str:translate [\$str:reverse [\$str:replace \$mine "\\n" \'\']] \'ACGT\' \'TGCA\'] \$from \$len] 60] "\\n"]]]
    [\$io:write-string \$out "|"]]]
[; the whole complement, cut at K ]
[?def put2 impure (\$out \$mine \$k)
  [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:translate [\$str:reverse [\$str:replace \$mine "\\n" \'\']] \'ACGT\' \'TGCA\'] \$k] "-"]]]
    [\$io:write-string \$out "|"]]]
[?def deep impure (\$out \$n \$k \$lim)
  [?let [= \$mine [\$str-repeat "${line60}\\n" \$n]]
        [= \$len [- [\$str:length \$mine] [\$str:count \$mine "\\n"]]]
        [= \$r [?if [< \$k \$lim] [then [\$deep \$out \$n [+ \$k 1] \$lim]] [else 0]]]
        [= \$w [\$put \$out \$mine [+ \$k 1] \$len]]
    [+ \$r \$len]]]
[; operands the fused texts take and ones they leave to the calls\' own path ]
[?def edges impure (\$out \$n)
  [?let [= \$mine [\$str-repeat "${line60}\\n" \$n]]
        [= \$len [* \$n 60]]
        [= \$odd [\$concat [\$str-repeat "ACGT\\n" \$n] "é" [\$str-repeat "TTGA\\n" \$n]]]
    [?do [\$put \$out \$mine 1 \$len]
         [\$put \$out \$mine 8 [- \$len 100]]
         [\$put \$out \$mine 0 [+ \$len 99999]]
         [\$put \$out \$mine -5 100]
         [\$put \$out \$mine \$len \$len]
         [\$put \$out \$mine [+ \$len 1] \$len]
         [\$put \$out \$mine 5000 4000]
         [\$put \$out \$odd 2 [* \$n 6]]
         [\$put \$out "ACGT\\r\\nTTGA" 1 9]
         [\$put \$out "\\n\\n" 1 9]
         [\$put \$out \'\' 1 9]
         [\$put2 \$out \$mine 60]
         [\$put2 \$out \$mine 7]
         [\$put2 \$out \$mine 100000]
         [\$put2 \$out \$odd 3]
         [\$put2 \$out \'\' 3]
         [\$put \$out \$mine 3 \$len]
         [\$put2 \$out \$mine 61]
         0]]]
[?def main impure (\$path \$n \$lim)
  [?let [= \$out [\$io:open \$path "w"]]
        [= \$v [\$deep \$out \$n 1 \$lim]]
        [= \$e [\$edges \$out [?if [> \$n 300] [then 300] [else \$n]]]]
        [= \$c [\$io:close \$out]]
    \$v]]
[?let [= \$a [\$env:argv]]
  [?do [\$env:write-line [?str "{[\$main [\$nth \$a 2] [\$str:to-int [\$nth \$a 3]] [\$str:to-int [\$nth \$a 4]]]}"]]
       [\$env:exit 0]]]
'

struct Run {
	code  int
	out   string
	err   string
	gave  int
	again int
	bytes string
}

// sh runs CMD with FILE as the program's path argument and answers its exit code, its two
// streams, the writes that kept their blocks (the lines under CX_WRITE_JOIN_TRACE) and the file
// written
fn sh(cmd string, dir string, file string) Run {
	so := os.join_path(dir, 'out.txt')
	se := os.join_path(dir, 'err.txt')
	os.rm(file) or {}
	r := os.execute("perl -e 'alarm 900; exec @ARGV' ${cmd} > ${os.quoted_path(so)} 2> ${os.quoted_path(se)}")
	err := os.read_file(se) or { '' }
	mut gave := 0
	mut again := 0
	for l in err.split_into_lines() {
		if l.starts_with('cx-write-join: kept') {
			gave++
			again += l.all_after(' again ').int()
		}
	}
	return Run{
		code:  r.exit_code
		out:   (os.read_file(so) or { '' }).trim_space()
		err:   err
		gave:  gave
		again: again
		bytes: os.read_file(file) or { '<no file>' }
	}
}

fn kit_ok() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn test_a_native_write_of_joined_chunks_in_place_keeps_its_blocks() {
	if !kit_ok() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'native_write_join_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'p.cx')
	os.write_file(p, prog) or { panic(err) }
	exe := os.join_path(dir, 'p')
	file := os.join_path(dir, 'written.txt')
	home := 'env HOME=${os.quoted_path(dir)}'
	n := 17200
	levels := 40
	b := sh('${home} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(exe)} -- ${os.quoted_path(file)} 200 3',
		dir, file)
	assert b.code == 0, 'cx build --native --native-only exits ${b.code}: ${b.err}'
	assert os.exists(exe), 'the executable is written'
	w := sh('${home} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} ${os.quoted_path(file)} ${n} ${levels}',
		dir, file)
	assert w.code == 0, 'the walker exits ${w.code}: ${w.err}'
	assert w.out == '${levels * n * 60}', 'the walker answered ${w.out}'
	assert w.bytes.len > levels * n * 60, 'the walker wrote ${w.bytes.len} bytes'
	on := sh('${home} CX_NATIVE_STRICT=1 CX_WRITE_JOIN_TRACE=1 ${os.quoted_path(exe)} ${os.quoted_path(file)} ${n} ${levels}',
		dir, file)
	off := sh('${home} CX_NATIVE_STRICT=1 CX_WRITE_JOIN_TRACE=1 CX_WRITE_JOIN_OWN=0 ${os.quoted_path(exe)} ${os.quoted_path(file)} ${n} ${levels}',
		dir, file)
	eprintln('native_write_join: ${on.gave} writes in place kept their blocks (${levels} levels), ${on.again} texts made in a kept block; fused write off kept ${off.gave}')
	for r in [on, off] {
		assert r.code == 0, 'the executable under the strict check exits ${r.code}: ${r.err}'
		assert !r.err.contains('cx-native: fell back'), r.err
		assert r.out == w.out, 'the executable answered ${r.out}, the walker ${w.out}'
		assert r.bytes.len == w.bytes.len, 'the executable wrote ${r.bytes.len} bytes, the walker ${w.bytes.len}'
		assert r.bytes == w.bytes, 'the file the executable wrote is not the walker\'s'
	}
	assert off.gave == 0, 'CX_WRITE_JOIN_OWN=0 still kept blocks'
	assert on.gave >= levels, '${on.gave} of the ${levels} levels\' writes of joined chunks in place kept their blocks — in a native def each write leaves its texts to the collector'
	assert on.again >= 2 * (levels - 1), '${on.again} of the recursion\'s ${2 * levels} texts were made in a block an earlier write kept — every level after the first makes both of its texts so'
}
