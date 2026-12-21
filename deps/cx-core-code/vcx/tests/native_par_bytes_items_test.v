module main

import os
import testenv

// native_par_bytes_items_test.v — a [par] map whose items are BYTES runs on the
// native parallel loop's workers in an executable built `cx build --native
// --native-only` (https://github.com/cx-home/cx-private/issues/2119, slice S1).
// mandelbrot's card port (cx-examples benchmarks/mandelbrot: run.cx calls an
// impure write-rows that counts a [?for] over a bare [par] map of a range, 8
// rows a call, the body a partial call of a def that packs a row's bytes with
// [$bytes:pack], each row written with [$io:write-bytes]) ran every row on
// one thread: gen_par_native refused the loop at its item gate (an opaque
// item, t.elem.k == .opq), so the map was generated as the serial native loop
// ('[par] map value as a loop', no ctx->par in the emitted C; box-2: 10.84
// CPU-s in 11.25 s at 16,000). Each worker now answers its rows' packed
// values in its own opaque list and the caller's thread takes them at the
// join. The executable writes the walker's bytes under CX_NATIVE_STRICT=list,
// its trace names the native [par] loop over the 8 items, and
// CX_NATIVE_PAR_BYTES=0 (the off arm) runs the serial native loop to the same
// bytes.

const npb_program = "[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?def inside (\$cr \$ci)
  [?loop [= \$step 0] [= \$zr 0.0e0] [= \$zi 0.0e0]
    [?let [= \$tr [* \$zr \$zr]] [= \$ti [* \$zi \$zi]]
      [?if [> [+ \$tr \$ti] 4.0e0]
        [then [break false]]
        [else [?if [= \$step 50]
                [then [break true]]
                [else [continue [+ \$step 1] [+ [- \$tr \$ti] \$cr] [+ [* 2.0e0 \$zr \$zi] \$ci]]]]]]]]]
[?def row (\$size \$y)
  [?let [= \$n [cast \$size :float]]
        [= \$ci [- [/ [* 2.0e0 \$y] \$n] 1.0e0]]
        [= \$packed [?for [in \$j [\$range 0 [- [\$idiv [+ \$size 7] 8] 1]]]
                     [yield [\$sum [?for [in \$k [\$range 0 7]]
                                    [yield [?let [= \$x [+ [* 8 \$j] \$k]]
                                             [?if [and [< \$x \$size] [\$inside [- [/ [* 2.0e0 \$x] \$n] 1.5e0] \$ci]]
                                               [then [\$pow 2 [- 7 \$k]]]
                                               [else 0]]]]]]]]]
    [\$bytes:pack [?str \"{[\$count \$packed]}B\"] \$packed]]]
[?def write-rows impure (\$out \$size \$from \$to)
  [\$count [?for [in \$r [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]]
            [yield [\$io:write-bytes \$out \$r]]]]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$out [\$io:open \"/dev/stdout\" \"w\"]]
           [= \$header [\$io:write-bytes \$out [\$bytes:from-string-utf8 [?str \"P4\\n{\$n} {\$n}\\n\"]]]]
           [= \$w [?for [in \$from [\$range 0 [- \$n 1] 8]]
                   [yield [\$write-rows \$out \$n \$from [\$min ([+ \$from 8], \$n)]]]]]
       [\$io:close \$out]]
     [\$env:exit 0]]
"

fn npb_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// npb_run runs CMD with its stdout (the bitmap's bytes) to a file of DIR and
// its stderr (the trace) to another: (exit code, bytes, trace)
fn npb_run(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

fn test_a_par_map_of_bytes_rows_runs_on_the_native_workers() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npb-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, npb_program) or { panic(err) }
	hm := 'HOME=${os.quoted_path(dir)}'
	wrc, wb, we := npb_run(dir, 'walker', 'env ${hm} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 64')
	assert wrc == 0, 'walker: ${we}'
	assert wb.len == 'P4\n64 64\n'.len + 64 * 8, 'walker bytes: ${wb.len}'
	if !npb_kit() {
		return
	}
	out := os.join_path(dir, 'mb')
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	assert !b.output.contains('fell back'), 'fell back: ${b.output}'
	rc, nb, ne := npb_run(dir, 'native', 'env ${hm} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 64')
	assert rc == 0, 'strict run: ${ne}'
	assert !ne.contains('fell back'), 'strict run fell back: ${ne}'
	assert nb == wb, 'native bytes (${nb.len}) differ from the walker\'s (${wb.len})'
	assert ne.split_into_lines().any(it.starts_with('cx-native: native [par] loop, 8 items on ')), 'the [par] map of bytes rows ran as the serial native loop (no native [par] loop line over 8 items): ${ne.split_into_lines().filter(it.contains("par]")).join(" | ")}'
	// the off arm: the serial native loop, the same bytes
	orc, ob, oe := npb_run(dir, 'off', 'env ${hm} CX_NATIVE_PAR_BYTES=0 CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 64')
	assert orc == 0, 'off arm run: ${oe}'
	assert ob == wb, 'off arm bytes (${ob.len}) differ from the walker\'s (${wb.len})'
	assert !oe.contains('cx-native: native [par] loop, '), 'CX_NATIVE_PAR_BYTES=0 still ran the native [par] loop'
}
