module main

import os
import runtime
import testenv

// native_par_keep_from_test.v — https://github.com/cx-home/cx-private/issues/2119
// P1c (RULING design-private2119g 16:58 ET 12-05): the pool keeps its threads
// only once a SECOND [par] call has come (CX_NATIVE_PAR_KEEP_FROM, default 2;
// 1 = every call's threads are kept, the arm before). A parked thread holds
// its stack's top page whatever it gives back — 18 threads x 16 KB = 0.28 MB
// under the caller's join of a program that makes one [par] call and never
// uses them again (the ORIGINAL mandelbrot program at 2,000 rows: 7.66 MB
// against 7.24 with CX_NATIVE_PAR_POOL=0 after P1, box-p split1.log). Read
// from executables built `cx build --native --native-only`:
// (1) the ORIGINAL program (one call), 2,000 rows: the call's trace line says
//     its threads ended (not with CX_NATIVE_PAR_KEEP_FROM=1); equal bytes;
//     macOS: the peak (the lowest of three /usr/bin/time -l reads) is within
//     0.2 MB of the CX_NATIVE_PAR_POOL=0 arm's (8 workers or more);
// (2) a program of THREE calls of 683 rows of 2,048: the first call's
//     threads end with it, so the second finds every worker without a
//     thread (the line's 'W started on demand of W'), starts its own and
//     keeps them, and the third finds some kept (fewer than W without one);
//     with CX_NATIVE_PAR_KEEP_FROM=1 no call's threads end and the second
//     call already finds the first's; equal bytes.

const nkf_lib = '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/io\' as=io]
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
[?def rows scope=public (\$size \$from \$to)
  [\$bytes:concat ([?splice [?map [\$range \$from [- \$to 1]] [using [\$row \$size _]] [par]]])]]
[?def main scope=public (\$size)
  [\$bytes:concat ([\$bytes:from-string-utf8 [?str "P4\\n{\$size} {\$size}\\n"]], [\$rows \$size 0 \$size])]]
'

const nkf_run = '[?lib \'./mandelbrot.cx\' as=s]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?do [\$io:write-file-bytes "/dev/stdout" [\$s:main [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
'

const nkf_three = '[?lib \'./mandelbrot.cx\' as=s]
[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?do [\$io:write-file-bytes "/dev/stdout" [\$bytes:concat ([\$s:rows 2048 0 683], [\$s:rows 2048 683 1366], [\$s:rows 2048 1366 2048])]]
     [\$env:exit 0]]
'

// nkf_calls: the lines the [par] calls on the kept threads end with, in order
fn nkf_calls(trace string) []string {
	return trace.split_into_lines().filter(it.starts_with('cx-native: [par] loop on the kept threads'))
}

// nkf_missing reads a call line's 'N started on demand of W': N, the workers
// the call found with no kept thread (it starts threads for them while rows
// are left), and W; (-1, -1) for a line without it
fn nkf_missing(line string) (int, int) {
	if !line.contains(' started on demand of ') {
		return -1, -1
	}
	n := line.all_before(' started on demand of ').all_after_last(' ').int()
	w := line.all_after(' started on demand of ').all_before(';').trim_space().int()
	return n, w
}

// nkf_run_out runs CMD with its stdout to a file of DIR and its stderr to
// another: (exit code, bytes, stderr)
fn nkf_run_out(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// nkf_peaks_mb: each arm's lowest peak in MB (a peak is a high-water mark: the lowest run is
// the arm's own), the arms (ENVS) run in turn ROUNDS times so a change of the box's load
// meets every arm alike; -1 for an arm a run of which failed. The arms ran three times
// each, one arm after the other, until https://github.com/cx-home/cx-private/issues/2188:
// red once in the whole-suite read of landed head 7f57c4c3c, read just after the suite
// (6.70 MB against 6.48 + 0.2), green alone on a quiet box-2 (6.43-6.46 against 6.48-6.54)
fn nkf_peaks_mb(envs []string, out string, rows int, rounds int) []f64 {
	mut lo := []f64{len: envs.len, init: 1.0e9}
	for _ in 0 .. rounds {
		for i, env in envs {
			if lo[i] < 0 {
				continue
			}
			r :=
				os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(out)} ${rows} >/dev/null')}")
			if r.exit_code != 0 {
				lo[i] = -1
				continue
			}
			for l in r.output.split_into_lines() {
				if l.contains('maximum resident set size') {
					p := l.trim_space().all_before(' ').f64() / 1048576.0
					if p < lo[i] {
						lo[i] = p
					}
				}
			}
		}
	}
	return lo.map(if it > 1.0e8 { -1.0 } else { it })
}

fn nkf_build(dir string, hm string, cx string, src string, out string) {
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' sh -c ${os.quoted_path('cd ${os.quoted_path(dir)} && env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${src} -o ${os.quoted_path(out)} -- 2000')}")
	assert b.exit_code == 0, '--native-only build of ${src}: ${b.output}'
}

fn test_the_pool_keeps_its_threads_from_the_second_call() {
	$if !vgc ? {
		return
	}
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	w := runtime.nr_cpus()
	if w < 2 {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nkf-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	os.write_file(os.join_path(dir, 'mandelbrot.cx'), nkf_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), nkf_run) or { panic(err) }
	os.write_file(os.join_path(dir, 'three.cx'), nkf_three) or { panic(err) }
	one := os.join_path(dir, 'mb')
	three := os.join_path(dir, 'mb3')
	nkf_build(dir, hm, cx, 'run.cx', one)
	nkf_build(dir, hm, cx, 'three.cx', three)
	// (1) one call
	q := os.quoted_path(one)
	rows := 2000
	rc1, b1, e1 := nkf_run_out(dir, 'on', 'env ${hm} CX_NATIVE_TRACE=1 ${q} ${rows}')
	assert rc1 == 0, 'run: ${e1}'
	rc0, b0, e0 := nkf_run_out(dir, 'off',
		'env ${hm} CX_NATIVE_TRACE=1 CX_NATIVE_PAR_KEEP_FROM=1 ${q} ${rows}')
	assert rc0 == 0, 'CX_NATIVE_PAR_KEEP_FROM=1 run: ${e0}'
	c1 := nkf_calls(e1)
	c0 := nkf_calls(e0)
	println('native_par_keep_from: one call of ${rows} rows: ${c1.join(' | ')}')
	assert b1.len == 'P4\n2000 2000\n'.len + 2000 * 2000 / 8, 'bytes: ${b1.len}'
	assert b1 == b0, 'the arms write different bytes (${b1.len} / ${b0.len})'
	assert c1.len == 1 && c0.len == 1, 'one [par] call on the kept threads at ${rows} rows: ${c1.len} / ${c0.len}'
	assert !c0[0].contains('threads ended'), 'CX_NATIVE_PAR_KEEP_FROM=1 ended the call\'s threads: ${c0[0]}'
	assert c1[0].contains('threads ended'), 'the threads of a program\'s one [par] call stayed parked: ${c1[0]}'
	// (2) three calls
	q3 := os.quoted_path(three)
	rc3, b3, e3 := nkf_run_out(dir, 'on3', 'env ${hm} CX_NATIVE_TRACE=1 ${q3}')
	assert rc3 == 0, 'three calls: ${e3}'
	rk3, k3, ke3 := nkf_run_out(dir, 'off3',
		'env ${hm} CX_NATIVE_TRACE=1 CX_NATIVE_PAR_KEEP_FROM=1 ${q3}')
	assert rk3 == 0, 'three calls, CX_NATIVE_PAR_KEEP_FROM=1: ${ke3}'
	t := nkf_calls(e3)
	kt := nkf_calls(ke3)
	println('native_par_keep_from: three calls: ${t.join(' | ')}')
	println('native_par_keep_from: three calls, CX_NATIVE_PAR_KEEP_FROM=1: ${kt.join(' | ')}')
	assert b3.len == 2048 * 2048 / 8, 'three calls: bytes ${b3.len}'
	assert b3 == k3, 'three calls: the arms write different bytes (${b3.len} / ${k3.len})'
	assert t.len == 3 && kt.len == 3, 'three [par] calls on the kept threads: ${t.len} / ${kt.len}'
	assert t[0].contains('threads ended'), 'the first call\'s threads were kept: ${t[0]}'
	assert !t[1].contains('threads ended') && !t[2].contains('threads ended'), 'a later call\'s threads ended: ${t[1]} | ${t[2]}'
	m2, w2 := nkf_missing(t[1])
	m3, w3 := nkf_missing(t[2])
	km2, kw2 := nkf_missing(kt[1])
	assert w2 > 0 && m2 == w2, 'the second call found a thread of the first kept (${m2} of ${w2} workers without one): ${t[1]}'
	assert w3 > 0 && m3 < w3, 'the third call found none of the second\'s threads kept (${m3} of ${w3} workers without one): ${t[2]}'
	assert !kt.any(it.contains('threads ended')), 'CX_NATIVE_PAR_KEEP_FROM=1 ended a call\'s threads: ${kt.join(' | ')}'
	assert kw2 > 0 && km2 < kw2, 'CX_NATIVE_PAR_KEEP_FROM=1: the second call found none of the first\'s threads kept (${km2} of ${kw2}): ${kt[1]}'
	if os.user_os() != 'macos' {
		return
	}
	peaks := nkf_peaks_mb([hm, '${hm} CX_NATIVE_PAR_KEEP_FROM=1', '${hm} CX_NATIVE_PAR_POOL=0'],
		one, rows, 5)
	pk, pk0, pp := peaks[0], peaks[1], peaks[2]
	println('native_par_keep_from: one call of ${rows} rows on W=${w}: peak ${pk:.2f} MB, ${pk0:.2f} MB with CX_NATIVE_PAR_KEEP_FROM=1, ${pp:.2f} MB with CX_NATIVE_PAR_POOL=0')
	assert pk > 0 && pk0 > 0 && pp > 0, 'a peak run failed'
	if w < 8 {
		return
	}
	assert pk <= pp + 0.2, 'a one-call program\'s peak is over CX_NATIVE_PAR_POOL=0\'s: ${pk:.2f} MB vs ${pp:.2f} MB (CX_NATIVE_PAR_KEEP_FROM=1: ${pk0:.2f})'
}
