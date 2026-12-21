module main

import os
import testenv

// native_par_many_calls_test.v — https://github.com/cx-home/cx-private/issues/2119
// (RULING design-private2119g 17:16 ET 12-05): a program of MANY [par] calls
// collects between its calls. The collector's trigger is held over a [par]
// bytes call (S8, and the image of rows written in place holds it too) so
// that no collection stops the workers inside the call; the release used to
// forgive the call's allocation (V's gc_release_trigger: the live heap now
// plus the headroom before the hold), so over 63 calls of 256 mandelbrot rows
// at 16,000 — each row written and dead at once — the trigger rose with every
// call and the collector all but stopped: 43-46 MB and 8 collections against
// 16.9-17.5 MB and 200 on the build before the hold, 14-16 MB and 133 with
// CX_NATIVE_PAR_GCHOLD=0 (box-2, W=28). The release now charges the call
// (native_par_gc_release: the trigger goes back to the higher of the trigger
// before the hold and the live heap now; CX_NATIVE_PAR_GCHOLD_CHARGE=0 the
// arm before). Read from an executable built `cx build --native
// --native-only`, 16,000 rows = 63 calls:
// - no collection starts inside a call (between a call's first trace line
//   and its kept-threads line), and at least one runs for every 10 calls;
// - the bytes equal the CX_NATIVE_PAR_GCHOLD=0 arm's and the arm before's;
// - macOS: the peak (the lowest of three /usr/bin/time -l reads) is within
//   3 MB of the CX_NATIVE_PAR_GCHOLD=0 arm's (core main read 17 MB where
//   that arm read 14-16), and the arm before is at least 5 MB over it (the
//   read's teeth).

const npmc_program = "[?lib 'cx-stdlib/bytes' as=bytes]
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

fn npmc_run(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// npmc_counts reads a trace: the [par] calls, the collections in the whole
// run, and those that started inside a call
fn npmc_counts(trace string) (int, int, int) {
	mut calls := 0
	mut all := 0
	mut inside := 0
	mut in_call := false
	for l in trace.split_into_lines() {
		if l.starts_with('cx-native: native [par] loop, ') && l.contains(' items') {
			in_call = true
			calls++
		} else if l.starts_with('cx-native: [par] loop on the kept threads') {
			in_call = false
		} else if l.starts_with('[gc ') && l.contains('] marked=') {
			all++
			if in_call {
				inside++
			}
		}
	}
	return calls, all, inside
}

// npmc_peak_mb: the lowest peak of three runs, in MB; -1 when a run fails
fn npmc_peak_mb(env string, out string, rows int) f64 {
	mut lo := 1.0e9
	for _ in 0 .. 3 {
		r :=
			os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env ${env} /usr/bin/time -l ${os.quoted_path(out)} ${rows} >/dev/null')}")
		if r.exit_code != 0 {
			return -1
		}
		for l in r.output.split_into_lines() {
			if l.contains('maximum resident set size') {
				p := l.trim_space().all_before(' ').f64() / 1048576.0
				if p < lo {
					lo = p
				}
			}
		}
	}
	return if lo > 1.0e8 { -1 } else { lo }
}

fn test_a_program_of_many_par_calls_collects_between_them() {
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
	dir := os.join_path(os.temp_dir(), 'cx-npmc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, npmc_program) or { panic(err) }
	hm := 'HOME=${os.quoted_path(dir)}'
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 2000")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	rows := 16000
	tr := 'CX_NATIVE_TRACE=1 VGC_GCTRACE=2'
	rc, nb, ne := npmc_run(dir, 'on', 'env ${hm} ${tr} ${q} ${rows}')
	assert rc == 0, 'run: ${ne.len}'
	hrc, hb, he := npmc_run(dir, 'nohold', 'env ${hm} ${tr} CX_NATIVE_PAR_GCHOLD=0 ${q} ${rows}')
	assert hrc == 0, 'CX_NATIVE_PAR_GCHOLD=0 run: ${he.len}'
	orc, ob, oe := npmc_run(dir, 'before', 'env ${hm} ${tr} CX_NATIVE_PAR_GCHOLD_CHARGE=0 ${q} ${rows}')
	assert orc == 0, 'CX_NATIVE_PAR_GCHOLD_CHARGE=0 run: ${oe.len}'
	calls, all, inside := npmc_counts(ne)
	_, hall, _ := npmc_counts(he)
	_, oall, _ := npmc_counts(oe)
	println('native_par_many_calls: ${rows} rows in ${calls} [par] calls: ${all} collections, ${inside} inside a call; ${hall} with CX_NATIVE_PAR_GCHOLD=0, ${oall} with CX_NATIVE_PAR_GCHOLD_CHARGE=0')
	assert nb.len == 'P4\n16000 16000\n'.len + 16000 * 16000 / 8, 'bytes: ${nb.len}'
	assert nb == hb && nb == ob, 'the arms write different bytes (${nb.len} / ${hb.len} / ${ob.len})'
	assert calls >= 60, 'the [par] maps did not run as native loops on the kept threads: ${calls} calls'
	assert inside == 0, '${inside} collections started inside a [par] call with the trigger held'
	assert all * 10 >= calls, '${all} collections over ${calls} [par] calls: the hold keeps the collector off a program of many calls (CX_NATIVE_PAR_GCHOLD=0: ${hall}, CX_NATIVE_PAR_GCHOLD_CHARGE=0: ${oall})'
	if os.user_os() != 'macos' {
		return // /usr/bin/time -l is macOS's
	}
	pk := npmc_peak_mb(hm, out, rows)
	hpk := npmc_peak_mb('${hm} CX_NATIVE_PAR_GCHOLD=0', out, rows)
	opk := npmc_peak_mb('${hm} CX_NATIVE_PAR_GCHOLD_CHARGE=0', out, rows)
	println('native_par_many_calls: peak ${pk:.1f} MB, ${hpk:.1f} MB with CX_NATIVE_PAR_GCHOLD=0, ${opk:.1f} MB with CX_NATIVE_PAR_GCHOLD_CHARGE=0')
	assert pk > 0 && hpk > 0 && opk > 0, 'a peak run failed'
	assert opk >= pk + 5.0, 'CX_NATIVE_PAR_GCHOLD_CHARGE=0 peaks ${opk:.1f} MB vs ${pk:.1f} MB: the read has no teeth here'
	// the rows written in place: a call's image goes when its rows are written — the program
	// holds one image, not every call's (P7: the caller's table of sinks kept all 63, 44 MB)
	spk := npmc_peak_mb('${hm} CX_NATIVE_PAR_SINK=0', out, rows)
	println('native_par_many_calls: peak ${pk:.1f} MB, ${spk:.1f} MB with CX_NATIVE_PAR_SINK=0')
	assert spk > 0, 'a peak run failed'
	assert pk <= spk + 1.0, 'the rows\' images of every [par] call stay held: ${pk:.1f} MB vs ${spk:.1f} MB with CX_NATIVE_PAR_SINK=0'
	assert pk <= hpk + 3.0, 'the hold over each [par] call costs a program of many calls its peak: ${pk:.1f} MB vs ${hpk:.1f} MB with CX_NATIVE_PAR_GCHOLD=0'
}
