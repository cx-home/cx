module main

import os
import time
import testenv

// native_for_round_regrow_test.v — cx-private#2052 (mandelbrot's time row,
// 1.99 of Go's on box-p): a comprehension that yields plain values keeps its
// output collection across a round-release (for_round_release). The release
// copied the collection back into the arena with no room to grow (capacity =
// length), so the next round's push grew it at twice its length — and that
// growth, with the copy, was measured from the mark taken at the first round:
// past half an arena chunk (about 2,000 elements) EVERY later round released
// again and copied the whole collection twice. O(n^2) in the rounds up to the
// stack copy's bound (16,384 words). mandelbrot 16000's row packs 2,000 bytes
// a row: a built OUT spent 55 % of its samples in memmove (box-2 arm64, core
// main 554e0270). Here: one def yields N ints a call, called 30 times; the
// OUT built --native-only (trained on 100) answers as the walker does, and
// 16,000 elements a call run in well under the quadratic's time (5.4 s on
// 554e0270 box-2; linear ~0.05 s; bound 1 s).

fn nrg_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const nrg_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def row (\$n \$y)
  [?for [in \$j [\$range 0 [- \$n 1]]] [yield [\$sum [?for [in \$k [\$range 0 7]] [yield [+ \$j \$k \$y]]]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$t [\$sum [?for [in \$y [\$range 0 29]] [yield [\$count [\$row \$n \$y]]]]]]
      [= \$l [\$nth [\$row \$n 29] \$n]]
  [?do [\$env:write-line [?str "{\$t} {\$l}"]] [\$env:exit 0]]]
'

fn test_a_plain_yielding_comprehension_past_half_a_chunk_is_linear_in_the_rounds() {
	if !nrg_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nrg_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nrg_prog) or { panic(err) }
	out := os.join_path(dir, 'n')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	b :=
		os.execute("cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 100")
	assert b.exit_code == 0, 'build --native-only: ${b.output}'
	for n in [100, 3000, 16000] {
		w :=
			os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n}")
		assert w.exit_code == 0, 'walker ${n}: ${w.output}'
		sw := time.new_stopwatch()
		r :=
			os.execute("perl -e 'alarm 120; exec @ARGV' env CX_NATIVE_STRICT=list ${os.quoted_path(out)} ${n}")
		ms := sw.elapsed().milliseconds()
		assert r.exit_code == 0, 'native OUT ${n} rc ${r.exit_code} after ${ms} ms: ${r.output}'
		assert r.output.trim_space() == w.output.trim_space(), 'native ${r.output} vs walker ${w.output} at ${n}'
		assert w.output.trim_space() == '${30 * n} ${8 * (n - 1) + 28 + 8 * 29}', 'walker ${n}: ${w.output}'
		if n == 16000 {
			assert ms < 1000, 'native OUT, 30 calls of 16,000 yields, took ${ms} ms (every round past half a chunk released and copied the collection: quadratic; linear is ~0.05 s)'
		}
	}
}

// mandelbrot's shape (a row packs N/8 bytes, each summed from its eight
// pixels; 64 rows a block under [par], each block written as it is made):
// the room a round-release copy back leaves for growth (capacity twice the
// length) is given back when the row's comprehension ends (for_end_fit), so
// a block's rows do not keep it. With the room kept the peak at 16,000 rose
// 5,440 KB above the run at 1,000 (box-2 arm64), against 3,840 before the
// copy back left room.
const nrg_block_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/io\' as=io]
[?def row (\$size \$y)
  [?let [= \$packed [?for [in \$j [\$range 0 [- [\$idiv [+ \$size 7] 8] 1]]]
                     [yield [\$sum [?for [in \$k [\$range 0 7]]
                                    [yield [?let [= \$x [+ [* 8 \$j] \$k]]
                                             [?if [and [< \$x \$size] [= [\$mod [+ \$x \$y] 3] 0]]
                                               [then [\$pow 2 [- 7 \$k]]]
                                               [else 0]]]]]]]]]
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def rows (\$size \$from \$to)
  [\$bytes:concat ([?splice [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]])]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
       [?for [in \$from [\$range 0 [- \$n 1] 64]]
         [yield [\$io:append-file-bytes "/dev/stdout" [\$rows \$n \$from [\$min ([+ \$from 64], \$n)]]]]]]
     [\$env:exit 0]]
'

fn nrg_peak_kb(cmd string) int {
	r := os.execute("/usr/bin/time -l ${cmd} > /dev/null 2> ${os.quoted_path(os.temp_dir())}/nrg_t_${os.getpid()}")
	t := os.read_file('${os.temp_dir()}/nrg_t_${os.getpid()}') or { '' }
	if r.exit_code != 0 {
		return -1
	}
	for l in t.split_into_lines() {
		if l.contains('maximum resident set size') {
			return int(l.trim_space().all_before(' ').i64() / 1024)
		}
	}
	return -1
}

fn test_a_row_comprehension_gives_back_its_growth_room_at_its_end() {
	if !nrg_kit() {
		return
	}
	if os.user_os() != 'macos' {
		println('skip: the peak read uses /usr/bin/time -l (macOS)')
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nrgb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'b.cx')
	os.write_file(prog, nrg_block_prog) or { panic(err) }
	out := os.join_path(dir, 'n')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	b :=
		os.execute("cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 2000")
	assert b.exit_code == 0, 'build --native-only: ${b.output}'
	w := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 1000")
	r := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE_STRICT=list ${os.quoted_path(out)} 1000")
	assert w.exit_code == 0 && r.exit_code == 0, 'walker rc ${w.exit_code} / native rc ${r.exit_code}'
	assert r.output == w.output, 'the native bitmap differs from the walker\'s at 1,000 (${r.output.len} vs ${w.output.len} bytes)'
	// the room is a serial-path property: since
	// https://github.com/cx-home/cx-private/issues/2119 S1 the [par] map of
	// bytes rows runs on native workers (their memory is guarded by
	// native_par_pool_rss_test), so the peak read pins the serial row path
	sp := 'env CX_NATIVE_PAR_BYTES=0 ${os.quoted_path(out)}'
	rs := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE_PAR_BYTES=0 CX_NATIVE_STRICT=list ${os.quoted_path(out)} 1000")
	assert rs.exit_code == 0 && rs.output == w.output, 'the serial-path native bitmap differs from the walker\'s at 1,000 (rc ${rs.exit_code}, ${rs.output.len} vs ${w.output.len} bytes)'
	small := nrg_peak_kb('${sp} 1000')
	big := nrg_peak_kb('${sp} 16000')
	assert small > 0 && big > 0, 'no peak read (${small} / ${big})'
	assert big - small < 4500, 'mandelbrot-shaped rows at 16,000 peaked ${big - small} KB above the run at 1,000 on the serial row path (3,840 before the copy back left room): the rows keep the room a round-release left for growth'
}
