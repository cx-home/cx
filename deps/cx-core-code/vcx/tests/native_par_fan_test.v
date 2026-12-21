module main

import os
import runtime
import testenv

// native_par_fan_test.v — https://github.com/cx-home/cx-private/issues/2119
// S6 (run start): the first [par] call of a run started all W kept threads on
// the caller, one after another, before an item ran; a thread start and a
// parked thread's teardown at exit cost 10-25 us each, ~0.5 ms on a run whose
// map had 8 or 64 small rows (mandelbrot at N 8 / 64 / 500 against the Go
// twin). Now the caller starts one; each thread started for the call starts
// its two in the call's tree, only while items are left unclaimed. Read from
// the trace of an executable built `cx build --native --native-only` (the
// card's path: mandelbrot's rows, every row in ONE [par] call and one write,
// as cx-examples PR 429's run.cx), 'cx-native: [par] thread started (kept, T
// in all, by …)':
// (1) 1,024 rows (every item unclaimed while the threads come up): all W
//     threads started, ONE by the caller and W-1 by kept threads;
//     CX_NATIVE_PAR_FANOUT=0 (the arm before) starts the W on the caller; both
//     write the serial native loop's bytes (CX_NATIVE_PAR_BYTES=0);
// (2) 8 rows: at most min(8, W) threads, one by the caller, the walker's bytes.

const npf_program = '[?lib \'cx-stdlib/bytes\' as=bytes]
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

// npf_run runs CMD with its stdout to a file of DIR and its stderr (the
// trace) to another: (exit code, bytes, trace)
fn npf_run(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

fn npf_started(trace string, part string) int {
	return trace.split_into_lines().filter(it.starts_with('cx-native: [par] thread started')
		&& it.contains(part)).len
}

fn test_the_kept_threads_start_on_demand_one_by_the_caller() {
	w := runtime.nr_cpus()
	if w < 2 {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npf-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, npf_program) or { panic(err) }
	wrc, wb, we := npf_run(dir, 'walker',
		'env ${hm} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 8')
	assert wrc == 0, 'walker: ${we}'
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	assert !b.output.contains('fell back'), 'fell back: ${b.output}'
	q := os.quoted_path(out)
	// (1) 1,024 rows
	n := 1024
	rc, nb, ne := npf_run(dir, 'fan', 'env ${hm} CX_NATIVE_TRACE=1 ${q} ${n}')
	assert rc == 0, 'run: ${ne}'
	assert ne.split_into_lines().any(it.starts_with('cx-native: native [par] loop, ${n} items on ${w} workers')), 'no native [par] loop of ${n} items on ${w}: ${ne.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	all := npf_started(ne, '')
	caller := npf_started(ne, 'by the caller')
	kept := npf_started(ne, 'by kept thread')
	orc, ob, oe := npf_run(dir, 'off',
		'env ${hm} CX_NATIVE_TRACE=1 CX_NATIVE_PAR_FANOUT=0 ${q} ${n}')
	assert orc == 0, 'off arm: ${oe}'
	ocaller := npf_started(oe, 'by the caller')
	src, sb, se := npf_run(dir, 'serial', 'env ${hm} CX_NATIVE_PAR_BYTES=0 ${q} ${n}')
	assert src == 0, 'serial arm: ${se}'
	println('native_par_fan: ${n} rows on W=${w}: ${all} threads started, ${caller} by the caller, ${kept} by kept threads; CX_NATIVE_PAR_FANOUT=0: ${ocaller} by the caller')
	assert sb.len == 'P4\n${n} ${n}\n'.len + n * n / 8, 'serial bytes: ${sb.len}'
	assert nb == sb, 'fan-out bytes (${nb.len}) differ from the serial native loop\'s (${sb.len})'
	assert ob == sb, 'off arm bytes (${ob.len}) differ from the serial native loop\'s (${sb.len})'
	// a thread starts its two only while rows are still unclaimed, so how many
	// of the W come up is a race with the rows on any box (24 of 28 on box-2, 17
	// of 18 on box-p once the rows were written in place): at least half of W,
	// at most W, one by the caller and every other by a kept thread
	assert all >= (w + 1) / 2 && all <= w, '${all} threads started for ${n} rows, W=${w}'
	assert caller == 1, 'the caller started ${caller} threads (one, the rest by kept threads)'
	assert kept == all - 1, 'kept threads started ${kept} of ${all} (all but the caller\'s one)'
	assert ocaller == w, 'the off arm starts the W on the caller: ${ocaller}'
	// (2) 8 rows
	want := if w < 8 { w } else { 8 }
	rc8, nb8, ne8 := npf_run(dir, 'fan8', 'env ${hm} CX_NATIVE_TRACE=1 ${q} 8')
	assert rc8 == 0, 'run 8: ${ne8}'
	assert nb8 == wb, '8 rows: native bytes (${nb8.len}) differ from the walker\'s (${wb.len})'
	assert ne8.split_into_lines().any(it.starts_with('cx-native: native [par] loop, 8 items on ${want} workers')), 'no native [par] loop of 8 items: ${ne8}'
	all8 := npf_started(ne8, '')
	caller8 := npf_started(ne8, 'by the caller')
	println('native_par_fan: 8 rows on W=${w}: ${all8} threads started, ${caller8} by the caller')
	assert caller8 == 1, 'the caller started ${caller8} threads for 8 rows'
	assert all8 >= 1 && all8 <= want, '${all8} threads started for 8 rows'
}
