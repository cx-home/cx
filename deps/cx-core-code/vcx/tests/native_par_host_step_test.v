module main

import os
import testenv

// native_par_host_step_test.v — https://github.com/cx-home/cx-private/issues/2119
// (P6, T1's peak): a [par] map whose worker makes host calls (mandelbrot's
// rows, each packed with [$bytes:pack]) runs on its worker's host ctx, one
// call of the worker function per claim. A claim's loop left up to 32 KB of
// its steps in the worker's arena (the generated loop gives them back only
// past native_compact_bytes), and nothing gave them back before the next
// claim, so the peak grew with the claims — the bar program at 16,000 rows,
// 12 workers, CX_NATIVE_PAR_TAIL=0 with CX_NATIVE_PAR_HOST_CHUNK_DIV 8 / 16 /
// 32 / 64 peaked 44.5 / 44.5 / 47.8 / 53.8 MB (box-1), T1's guided tail (about
// 170 more claims at 18 workers) read +2.1 MB (box-p), and this file's 4,000
// rows 13 MB at 8 claims a worker against 52 MB at 64 (box-p). Now the arena
// of a host-path worker of an opaque-item map goes back to its start after
// each claim (CX_NATIVE_PAR_CLAIM_FREE=0 the arm before): the peak at 64
// claims a worker is within 2 MB of the peak at 8, and the bytes are equal.
// The arm before is read from an executable built with the 16,000 peak
// split's four switches at 0 (CX_NATIVE_SUM_NOLIST, CX_NATIVE_FOR_COUNTED,
// CX_NATIVE_PAR_ITEM_STEP, CX_NATIVE_FOR_ROUND_TOP; native_par_item_step_test):
// with them a claim's rounds give their steps back themselves, from the first
// round on, and CX_NATIVE_PAR_CLAIM_FREE=0 alone leaves nothing to grow (8.4
// MB at 64 claims against 8.3 at 8, box-p rs2.log) — the read had no teeth.

const nphs_program = '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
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
    [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def write-rows impure (\$out \$size \$from \$to)
  [\$count [?for [in \$r [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]]
            [yield [\$io:write-bytes \$out \$r]]]]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$out [\$io:open "/dev/stdout" "w"]]
           [= \$header [\$io:write-bytes \$out [\$bytes:from-string-utf8 [?str "P4\\n{\$n} {\$n}\\n"]]]]
           [= \$w [\$write-rows \$out \$n 0 \$n]]
       [\$io:close \$out]]
     [\$env:exit 0]]
'

fn nphs_peak_mb(dir string, env string, out string, rows int) (f64, string) {
	ob := os.join_path(dir, 'o.bin')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(out)} ${rows} >${os.quoted_path(ob)}')}")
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

// nphs_min_peak: the lower of two runs' peaks (a peak read is a high-water
// mark: the lower run is the arm's own), and the bytes written
fn nphs_min_peak(dir string, env string, out string, rows int) (f64, string) {
	mut lo := 1.0e9
	mut bs := ''
	for _ in 0 .. 2 {
		p, b := nphs_peak_mb(dir, env, out, rows)
		assert p > 0, 'run (${env}): ${b.len}'
		if p < lo {
			lo = p
		}
		bs = b
	}
	return lo, bs
}

fn test_host_path_worker_peak_does_not_grow_with_its_claims() {
	if os.user_os() != 'macos' {
		return
	}
	$if !vgc ? {
		return
	}
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} or no C compiler')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nphs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, nphs_program) or { panic(err) }
	hm := 'HOME=${os.quoted_path(dir)}'
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	// the arm before's executable: the rounds' own give-backs off too
	off := 'CX_NATIVE_SUM_NOLIST=0 CX_NATIVE_FOR_COUNTED=0 CX_NATIVE_PAR_ITEM_STEP=0 CX_NATIVE_FOR_ROUND_TOP=0'
	out0 := os.join_path(dir, 'mb0')
	b0 :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${off} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out0)} -- 64")
	assert b0.exit_code == 0, '--native-only build (the arm before): ${b0.output}'
	rows := 4000
	p8, b8 := nphs_min_peak(dir, '${hm} CX_NATIVE_PAR_HOST_CHUNK_DIV=8', out, rows)
	p64, b64 := nphs_min_peak(dir, '${hm} CX_NATIVE_PAR_HOST_CHUNK_DIV=64', out, rows)
	o64, ob64 := nphs_min_peak(dir,
		'${hm} ${off} CX_NATIVE_PAR_HOST_CHUNK_DIV=64 CX_NATIVE_PAR_CLAIM_FREE=0', out0, rows)
	println('native_par_host_step: ${rows} rows in one [par] call: peak ${p8:.1f} MB at 8 claims a worker, ${p64:.1f} MB at 64, ${o64:.1f} MB at 64 with CX_NATIVE_PAR_CLAIM_FREE=0 (built with the rounds\' four switches at 0)')
	assert b8.len == 'P4\n4000 4000\n'.len + 4000 * 4000 / 8, 'bytes: ${b8.len}'
	assert b64 == b8 && ob64 == b8, 'the arms write different bytes (${b8.len} / ${b64.len} / ${ob64.len})'
	assert o64 >= p8 + 4.0, 'CX_NATIVE_PAR_CLAIM_FREE=0 at 64 claims a worker peaks ${o64:.1f} MB vs ${p8:.1f} MB at 8: the read has no teeth here'
	assert p64 <= p8 + 2.0, 'the peak grows with the claims: ${p64:.1f} MB at 64 claims a worker, ${p8:.1f} MB at 8'
}
