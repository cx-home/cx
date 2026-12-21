module main

import os
import testenv

// native_pack_reuse_test.v — https://github.com/cx-home/cx-private/issues/2052
// (mandelbrot 16000's peak: 1.57 of Go on box-p). A row [$bytes:pack] makes
// inside a native run was two collector blocks (the pack's buffer and the
// value's copy of it), and with one allocating thread the collector's pacer
// reads allocation in 1 MB steps: ~1 MB of written rows stayed dirty beside a
// 256 KB headroom (rss 6,416 KB at 16000 against 4,672 KB for the same loop
// with no pack and no write; Go ~4,650). Now the pack writes ONE block, the
// write reads it where it lies, and once the round that made it is given back
// (the opaque list trimmed past it) and no host call other than that write
// ever read it, the next pack takes the block again: under CX_NATIVE_TRACE
// the run names each ('cx-native: pack block taken again'). A row any other
// host call read, a row put again past a round, a row the run answers: kept
// for the collector, as before. The answer is the walker's in every case.

fn npr_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// npr_check: SRC built --native-only writes the walker's bytes under
// CX_NATIVE_STRICT=list with no fallback; on the serial row path the trace
// names at least MIN blocks taken again, and none when CX_NATIVE_PACK_REUSE=0
// (the path before). Since https://github.com/cx-home/cx-private/issues/2119
// S1 a [par] map of bytes rows runs on native workers (each worker's rows live
// in its own arena, not the caller's round list), so the reuse read pins the
// serial path with CX_NATIVE_PAR_BYTES=0; the default (worker) arm keeps the
// answer and 'a row read or kept is never taken again'. The worker path's
// memory is guarded by native_par_pool_rss_test.
fn npr_check(name string, src string, min int) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npr-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	wf := os.join_path(dir, 'walker.out')
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} >${os.quoted_path(wf)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	want := os.read_file(wf) or { '' }
	assert want.len > 1000, '${name} walker wrote ${want.len} bytes'
	if !npr_kit() {
		return
	}
	out := os.join_path(dir, name)
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} >/dev/null")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	for arm in ['workers', 'serial', 'off'] {
		errf := os.join_path(dir, 'run.err')
		nf := os.join_path(dir, 'native.out')
		sw := match arm {
			'serial' { 'CX_NATIVE_PAR_BYTES=0 ' }
			'off' { 'CX_NATIVE_PAR_BYTES=0 CX_NATIVE_PACK_REUSE=0 ' }
			else { '' }
		}
		run := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} ${sw}CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} >${os.quoted_path(nf)} 2>${os.quoted_path(errf)}")
		trace := os.read_file(errf) or { '' }
		assert run.exit_code == 0, '${name} strict run (${arm}): ${trace}'
		assert !trace.contains('fell back'), '${name} strict run fell back: ${trace}'
		got := os.read_file(nf) or { '' }
		assert got == want, '${name} (${arm}): native wrote ${got.len} bytes, the walker ${want.len}; the first difference at ${npr_diff(got, want)}'
		again := trace.split_into_lines().filter(it.starts_with('cx-native: pack block taken again')).len
		if arm == 'off' {
			assert again == 0, '${name}: ${again} blocks taken again under CX_NATIVE_PACK_REUSE=0'
		} else if arm == 'serial' {
			assert again >= min, '${name}: ${again} pack blocks taken again on the serial row path (want >= ${min})'
		}
		if min == 0 {
			assert again == 0, '${name} (${arm}): ${again} pack blocks taken again (want none: every row is read or kept)'
		}
	}
}

fn npr_diff(a string, b string) int {
	n := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. n {
		if a[i] != b[i] {
			return i
		}
	}
	return n
}

// mandelbrot's shape: sixteen rows of 2,000 bytes made under [par], each
// written as its own bytes, sixteen rounds — every round after the first
// packs into the blocks of a round before it
fn test_written_rows_give_their_blocks_to_the_next_round() {
	npr_check('rows', '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/io\' as=io]
[?def row (\$size \$y)
  [?let [= \$packed [?for [in \$j [\$range 0 [- \$size 1]]] [yield [+ 33 [\$mod [+ [* \$y 7] \$j] 90]]]]]
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def write-rows impure (\$out \$size \$from \$to)
  [\$count [?for [in \$r [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]]
            [yield [\$io:write-bytes \$out \$r]]]]]
[?do [?let [= \$out [\$io:open "/dev/stdout" "w"]]
           [= \$w [?for [in \$from [\$range 0 255 16]] [yield [\$write-rows \$out 2000 \$from [+ \$from 16]]]]]
       [\$io:close \$out]]
     0]
', 128)
}

// a row another host call reads (its slice, a concat over it) before the
// write is kept for the collector: no block is taken again
fn test_a_row_another_call_read_is_kept() {
	npr_check('read', '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/io\' as=io]
[?def row (\$size \$y)
  [?let [= \$packed [?for [in \$j [\$range 0 [- \$size 1]]] [yield [+ 33 [\$mod [+ [* \$y 7] \$j] 90]]]]]
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def write-rows impure (\$out \$size \$from \$to)
  [\$count [?for [in \$r [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]]
            [yield [\$io:write-bytes \$out [\$bytes:concat (\$r, [\$bytes:slice \$r 0 10])]]]]]]
[?do [?let [= \$out [\$io:open "/dev/stdout" "w"]]
           [= \$w [?for [in \$from [\$range 0 255 16]] [yield [\$write-rows \$out 2000 \$from [+ \$from 16]]]]]
       [\$io:close \$out]]
     0]
', 0)
}

// a row carried from one round of a loop to the next (put again past the
// round's release) and written there: the bytes are the walker's
fn test_a_row_carried_past_its_round_is_whole() {
	npr_check('carried', '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/io\' as=io]
[?def row (\$size \$y)
  [?let [= \$packed [?for [in \$j [\$range 0 [- \$size 1]]] [yield [+ 33 [\$mod [+ [* \$y 7] \$j] 90]]]]]
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def carry impure (\$out \$size \$n)
  [?loop [= \$y 0] [= \$prev [\$row \$size 0]]
    [?if [= \$y \$n]
      [then [break [\$bytes:length \$prev]]]
      [else [?let [= \$w [\$io:write-bytes \$out \$prev]]
                 [continue [+ \$y 1] [\$row \$size [+ \$y 1]]]]]]]]
[?do [?let [= \$out [\$io:open "/dev/stdout" "w"]]
           [= \$w [\$carry \$out 500 40]]
       [\$io:close \$out]]
     0]
', -1)
}
