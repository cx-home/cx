module main

import os
import testenv

// native_par_sink_test.v — https://github.com/cx-home/cx-private/issues/2119 F1 'rows written in
// place', condition (3) of design-private2119c's 13:52 RULING: a [par] map's bytes rows are now
// written by their workers into ONE image (a row's value views its slot) and a concat over the
// rows, end to end and whole, answers the image. Every other use of the rows answers byte for
// byte what the walker and the arm before (CX_NATIVE_PAR_SINK=0) answer: the concat shape
// (cx-examples c9883dc8^ run.cx), the write-rows shape (a write a row, cx-examples main), a row
// def that packs twice an item, one that packs a value that is not the item's answer, and rows
// of two widths. Each program is built `cx build --native --native-only`.

const nps_defs = "[?lib 'cx-stdlib/bytes' as=bytes]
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
[?def two (\$size \$y)
  [\$bytes:concat ([\$bytes:pack \"1B\" ([\$mod \$y 256])], [\$row \$size \$y])]]
[?def other (\$size \$y)
  [?let [= \$r [\$row \$size \$y]]
    [\$bytes:pack \"2B\" ([\$mod [\$bytes:length \$r] 256], [\$mod \$y 256])]]]
[?def mixed (\$size \$y)
  [\$row [- \$size [* 8 [\$mod \$y 3]]] \$y]]
"

// nps_main: the program's main for MODE — `cat` / `two` / `other` / `mixed` concat the map's rows
// (built by the def of that name) under the header, `apart` writes each row on its own
const nps_mains = {
	'cat':   '[?def rows (\$size) [\$bytes:concat ([?splice [?map [\$range 0 [- \$size 1]] [using [\$row \$size _]] [par]]])]]'
	'two':   '[?def rows (\$size) [\$bytes:concat ([?splice [?map [\$range 0 [- \$size 1]] [using [\$two \$size _]] [par]]])]]'
	'other': '[?def rows (\$size) [\$bytes:concat ([?splice [?map [\$range 0 [- \$size 1]] [using [\$other \$size _]] [par]]])]]'
	'mixed': '[?def rows (\$size) [\$bytes:concat ([?splice [?map [\$range 0 [- \$size 1]] [using [\$mixed \$size _]] [par]]])]]'
}

const nps_do_cat = '[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
       [\$io:write-file-bytes \"/dev/stdout\" [\$bytes:concat ([\$bytes:from-string-utf8 [?str \"P4\\n{\$n} {\$n}\\n\"]], [\$rows \$n])]]]
     [\$env:exit 0]]
'

const nps_apart = '[?def write-rows impure (\$out \$size \$from \$to)
  [\$count [?for [in \$r [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]]
            [yield [\$io:write-bytes \$out \$r]]]]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$out [\$io:open \"/dev/stdout\" \"w\"]]
           [= \$header [\$io:write-bytes \$out [\$bytes:from-string-utf8 [?str \"P4\\n{\$n} {\$n}\\n\"]]]]
           [= \$w [?for [in \$from [\$range 0 [- \$n 1] 16]]
                   [yield [\$write-rows \$out \$n \$from [\$min ([+ \$from 16], \$n)]]]]]
       [\$io:close \$out]]
     [\$env:exit 0]]
'

fn nps_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn nps_run(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

fn test_rows_used_apart_answer_as_the_walker_and_the_arm_before() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nps-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	kit := nps_kit()
	for mode in ['cat', 'apart', 'two', 'other', 'mixed'] {
		src := if mode == 'apart' { nps_defs + nps_apart } else { nps_defs + nps_mains[mode] + '\n' + nps_do_cat }
		prog := os.join_path(dir, '${mode}.cx')
		os.write_file(prog, src) or { panic(err) }
		for n in ['64', '203'] {
			wrc, wb, we := nps_run(dir, '${mode}-walker', 'env ${hm} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n}')
			assert wrc == 0, '${mode} ${n} walker: ${we}'
			assert wb.starts_with('P4\n${n} ${n}\n'), '${mode} ${n} walker answer: ${wb.len} B'
			if !kit {
				continue
			}
			out := os.join_path(dir, mode)
			if n == '64' {
				b := os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
				assert b.exit_code == 0, '${mode} --native-only build: ${b.output}'
			}
			rc, nb, ne := nps_run(dir, '${mode}-sink', 'env ${hm} CX_NATIVE_TRACE=1 ${os.quoted_path(out)} ${n}')
			assert rc == 0, '${mode} ${n} native run: ${ne}'
			assert nb == wb, '${mode} ${n}: the rows written in place (${nb.len} B) differ from the walker\'s (${wb.len} B)'
			if mode == 'cat' {
				// F1b: the map's rows travel as handles of their slots — none is a value in
				// the workers' or the caller's opaque list (the join's trace line counts them)
				// F1b: the map's rows join as handles of their slots — none is a value in
				// the caller's opaque list (the join's trace line counts them). P7 list cut
				// (b): the concat reads the joined array itself — the image, no list made
				// for the literal
				line := ne.all_after('opaque answers taken at the join').all_before('\n')
				assert line.contains('(${n} as sink handles, 0 values joined the list, '), '${mode} ${n}: the rows did not all join as sink handles: ${line}'
				assert ne.contains('the concat of its spliced rows answered the image (no list made of the rows)'), '${mode} ${n}: the concat made a list of the rows: ${ne.all_after('the concat of its spliced rows').all_before('\n')}'
				if n == '203' {
					// P7 list cut (a): a worker's loop takes its yield's word from the host,
					// so a row written in place is a handle in the worker already — its
					// list holds one value a chunk call at most (the chunk's first row is
					// packed before the loop reads the list's length), not one a row. Read
					// on 2,000 rows (chunks of several rows), the answer equal to the arm
					// before's
					brc, bb, be := nps_run(dir, '${mode}-big', 'env ${hm} CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 2000')
					assert brc == 0, '${mode} 2000 native run: ${be}'
					b0rc, b0b, b0e := nps_run(dir, '${mode}-big0', 'env ${hm} CX_NATIVE_PAR_SINK=0 ${os.quoted_path(out)} 2000')
					assert b0rc == 0, '${mode} 2000 CX_NATIVE_PAR_SINK=0 run: ${b0e}'
					assert bb == b0b, '${mode} 2000: the rows written in place (${bb.len} B) differ from CX_NATIVE_PAR_SINK=0 (${b0b.len} B)'
					bl := be.all_after('opaque answers taken at the join').all_before('\n')
					assert bl.contains('(2000 as sink handles, 0 values joined the list, '), '${mode} 2000: the rows did not all join as sink handles: ${bl}'
					wl := bl.all_after('joined the list, ').all_before(' values in the workers').int()
					println('native_par_sink: ${mode} N=2000: ${wl} values in the workers\' lists')
					assert wl * 2 < 2000, '${mode} 2000: the workers\' lists hold ${wl} values for 2000 rows — a row written in place is a value of its worker\'s list, not a handle'
				}
			} else if mode in ['two', 'other', 'mixed'] && ne.contains('opaque answers taken at the join') {
				// rows that are not the image's slots in order are read into the literal's
				// list and concatenated as before
				assert ne.contains('the concat of its spliced rows read ${n} rows into a list'), '${mode} ${n}: no read of the rows into a list: ${ne.all_after('the concat of its spliced rows').all_before('\n')}'
			}
			orc, ob, oe := nps_run(dir, '${mode}-sink0', 'env ${hm} CX_NATIVE_PAR_SINK=0 ${os.quoted_path(out)} ${n}')
			assert orc == 0, '${mode} ${n} CX_NATIVE_PAR_SINK=0 run: ${oe}'
			assert ob == wb, '${mode} ${n}: CX_NATIVE_PAR_SINK=0 (${ob.len} B) differs from the walker\'s (${wb.len} B)'
			println('native_par_sink: ${mode} N=${n} equal walker / sink / sink=0 (${wb.len} B; [par] loop ${ne.contains('cx-native: native [par] loop')})')
		}
	}
}
