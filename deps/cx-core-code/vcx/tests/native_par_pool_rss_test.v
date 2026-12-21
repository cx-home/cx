module main

import os
import testenv

// native_par_pool_rss_test.v — https://github.com/cx-home/cx-private/issues/2119
// S2 (par-pool-claim), the kept threads' memory: mandelbrot's card port shape
// (an impure def counting a [?for] over a bare [par] map of a range, each row
// a def packing its bytes with [$bytes:pack], written with [$io:write-bytes]),
// 256 rows a call, built `cx build --native --native-only` and run at 16,000:
// 63 [par] calls. With the workers on threads kept between calls the built
// program peaked at 276 MB against 59 MB with CX_NATIVE_PAR_POOL=0 (box-1,
// P1 d00880870 + P3 f740fca81): each call of a worker's function left its
// arena with the join. The pool's peak is now within 8 MB of the off arm's
// (RULED design-private2119d 00:13 ET 12-05: the bound guards that +216 MB
// class), and both write the same bytes. And within 8 MB of the peak with
// CX_NATIVE_PAR_GCHOLD=0: the collector's hold over a call (S8) moves a
// collection to the call's end, it does not forgive the call's bytes.

const nprss_program = "[?lib 'cx-stdlib/bytes' as=bytes]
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
           [= \$w [?for [in \$from [\$range 0 [- \$n 1] 256]]
                   [yield [\$write-rows \$out \$n \$from [\$min ([+ \$from 256], \$n)]]]]]
       [\$io:close \$out]]
     [\$env:exit 0]]
"

fn nprss_peak_mb(dir string, env string, out string) (f64, string) {
	ob := os.join_path(dir, 'o.bin')
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(out)} 16000 >${os.quoted_path(ob)}')}")
	if r.exit_code != 0 {
		return -1, r.output
	}
	b := os.read_file(ob) or { '' }
	for l in r.output.split_into_lines() {
		if l.contains('maximum resident set size') {
			return l.trim_space().all_before(' ').f64() / 1048576.0, b
		}
	}
	return -1, b
}

fn test_kept_threads_peak_within_a_megabyte_of_the_off_arm() {
	if os.user_os() != 'macos' {
		return // /usr/bin/time -l is macOS's
	}
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} or no C compiler')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nprss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, nprss_program) or { panic(err) }
	hm := 'HOME=${os.quoted_path(dir)}'
	out := os.join_path(dir, 'mb')
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 2000")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	mut on := 1.0e9
	mut off := 1.0e9
	mut bon := ''
	mut boff := ''
	mut nohold := 1.0e9
	for _ in 0 .. 2 {
		p, x := nprss_peak_mb(dir, hm, out)
		q, y := nprss_peak_mb(dir, '${hm} CX_NATIVE_PAR_POOL=0', out)
		h, z := nprss_peak_mb(dir, '${hm} CX_NATIVE_PAR_GCHOLD=0', out)
		assert p > 0 && q > 0 && h > 0, 'runs: ${x.len} ${y.len} ${z.len}'
		assert z == x, 'CX_NATIVE_PAR_GCHOLD=0 writes different bytes (${z.len} vs ${x.len})'
		on = if p < on { p } else { on }
		off = if q < off { q } else { off }
		nohold = if h < nohold { h } else { nohold }
		bon = x
		boff = y
	}
	assert bon.len > 0 && bon == boff, 'the arms write different bytes (${bon.len} vs ${boff.len})'
	println('native_par_pool_rss: 63 calls of 256 bytes rows at 16,000: peak ${on:.1f} MB kept threads, ${off:.1f} MB CX_NATIVE_PAR_POOL=0')
	assert on <= off + 8.0, 'the kept threads peak ${on:.1f} MB, the off arm ${off:.1f} MB'
	// the collector's hold over each call (S8) charges the call's bytes to the
	// next collection: 63 calls' dead rows are collected between the calls,
	// as with no hold (box-2 W=28, before: 43-46 MB held against 14-16, 8
	// collections against 133 — each call's rows were forgiven at its end)
	println('native_par_pool_rss: peak ${on:.1f} MB with the collector held over each call, ${nohold:.1f} MB CX_NATIVE_PAR_GCHOLD=0')
	assert on <= nohold + 8.0, 'the hold over each [par] call keeps the collector off a program of many calls: peak ${on:.1f} MB, ${nohold:.1f} MB with CX_NATIVE_PAR_GCHOLD=0'
}
