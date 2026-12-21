module main

import os
import testenv

// native_par_park_free_test.v — https://github.com/cx-home/cx-private/issues/2119
// P1 'parked, it holds nothing' (RULING design-private2119g 15:34 ET 12-05): a
// kept [par] thread gives its arena chunk cache back to the system when its
// share of a call ends, before the caller joins the answers. A worker's arena
// gives its 64 KB chunks to its thread's cache (cx_native_chunks.c, up to two
// a thread) and only the thread's exit unmapped them, so each parked thread
// held one chunk of a 2,000-row mandelbrot run and two at 16,000 under the
// caller's concat: the ORIGINAL program (cx-examples' mandelbrot.cx + run.cx)
// peaked 8.80 MB against 7.55 with CX_NATIVE_PAR_POOL=0 at 2,000 and 44.6
// against 42.2-42.7 at 16,000 (box-p read3.rc, 18 workers). Read from an
// executable built `cx build --native --native-only`, 2,000 rows:
// - the call's trace line names the chunks its threads gave back: more than 0
//   by default (the chunks unmapped) and with CX_NATIVE_PAR_PARK_FREE=2 (their
//   pages given back, the chunks kept mapped), 0 with CX_NATIVE_PAR_PARK_FREE=0
//   (the arm before);
// - the bytes of the three arms are equal;
// - macOS: the peak (the lowest of three /usr/bin/time -l reads) is within
//   0.8 MB of the CX_NATIVE_PAR_POOL=0 arm's (1.25-1.33 before; what is left
//   is each parked thread's top stack page, 18 x 16 KB on box-p, and the claim
//   shape, 0.16 MB; under 8 workers the peak rows are printed, not
//   asserted), and the arm before is over the default by what its parked
//   threads hold (the read's teeth). A worker's 250-word row leaves one page
//   of its one chunk written (the 16,000 peak split's cuts,
//   native_par_item_step_test), so the arm before holds the chunks the
//   default gave back times the page size: expect = g1 x os.page_size().
//   When expect is at least 0.25 MB the arm before peaks at least 0.6 x
//   expect over the default (box-p, 18 x 16 KB = 0.28 MB: 0.17 MB; rs1.log
//   read 6.61 vs 6.38 MB); under 0.25 MB the difference is under the read's
//   own spread (box-d3, 8 x 4 KB = 0.03 MB, the =2 arm reads over the =0
//   arm) and the row says 'teeth not asserted'
//   (https://github.com/cx-home/cx-core-code/issues/346).
// Every run sets CX_NATIVE_PAR_KEEP_FROM=1 (the threads of a program's first
// call are kept, as before P1c): the default pool ends them with the call.

const npk_lib = '[?lib \'cx-stdlib/bytes\' as=bytes]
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

const npk_run = '[?lib \'./mandelbrot.cx\' as=s]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?do [\$io:write-file-bytes "/dev/stdout" [\$s:main [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
'

// npk_run_out runs CMD with its stdout to a file of DIR and its stderr to
// another: (exit code, bytes, stderr)
fn npk_run_out(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// npk_gave_back reads the chunks the kept threads gave back from the line a
// [par] call on them ends with (-1: no such line, or it names none) and the
// workers the call had
fn npk_gave_back(trace string) (int, int) {
	mut gave := -1
	mut w := 0
	for l in trace.split_into_lines() {
		if !l.starts_with('cx-native: [par] loop on the kept threads') {
			continue
		}
		if l.contains('started on demand of ') {
			w = l.all_after('started on demand of ').all_before(';').trim_space().int()
		}
		if l.contains('the threads gave back ') {
			n := l.all_after('the threads gave back ').all_before(' ').int()
			gave = if gave < 0 { n } else { gave + n }
		}
	}
	return gave, w
}

// npk_peak_mb: the lowest peak of three runs (a peak is a high-water mark:
// the lowest run is the arm's own), in MB; -1 when a run fails
fn npk_peak_mb(env string, out string, rows int) f64 {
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

fn test_a_parked_kept_thread_holds_no_arena_chunk() {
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
	dir := os.join_path(os.temp_dir(), 'cx-npk-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// CX_NATIVE_PAR_KEEP_FROM=1: this file reads the PARKED threads of a
	// program's one call (by default the pool keeps them from call 2 on, P1c)
	hm := 'HOME=${os.quoted_path(dir)} CX_NATIVE_PAR_KEEP_FROM=1'
	os.write_file(os.join_path(dir, 'mandelbrot.cx'), npk_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), npk_run) or { panic(err) }
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' sh -c ${os.quoted_path('cd ${os.quoted_path(dir)} && env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o ${os.quoted_path(out)} -- 2000')}")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	rows := 2000
	rc1, b1, e1 := npk_run_out(dir, 'on', 'env ${hm} CX_NATIVE_TRACE=1 ${q} ${rows}')
	assert rc1 == 0, 'run: ${e1}'
	rc2, b2, e2 := npk_run_out(dir, 'adv',
		'env ${hm} CX_NATIVE_TRACE=1 CX_NATIVE_PAR_PARK_FREE=2 ${q} ${rows}')
	assert rc2 == 0, 'CX_NATIVE_PAR_PARK_FREE=2 run: ${e2}'
	rc0, b0, e0 := npk_run_out(dir, 'off',
		'env ${hm} CX_NATIVE_TRACE=1 CX_NATIVE_PAR_PARK_FREE=0 ${q} ${rows}')
	assert rc0 == 0, 'CX_NATIVE_PAR_PARK_FREE=0 run: ${e0}'
	g1, w := npk_gave_back(e1)
	g2, _ := npk_gave_back(e2)
	g0, _ := npk_gave_back(e0)
	println('native_par_park_free: ${rows} rows, the original program, ${w} workers: parked, the kept threads gave back ${g1} arena chunks, ${g2} with CX_NATIVE_PAR_PARK_FREE=2, ${g0} with CX_NATIVE_PAR_PARK_FREE=0')
	assert b1.len == 'P4\n2000 2000\n'.len + 2000 * 2000 / 8, 'bytes: ${b1.len}'
	assert b1 == b0 && b2 == b0, 'the arms write different bytes (${b1.len} / ${b2.len} / ${b0.len})'
	assert e1.contains('cx-native: [par] loop on the kept threads'), 'no [par] call on the kept threads at ${rows} rows: ${e1.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	assert g1 > 0, 'a parked kept thread gave no arena chunk back (${g1}; the call: ${e1.split_into_lines().filter(it.starts_with('cx-native: [par] loop on the kept threads')).join(' | ')})'
	assert g2 > 0, 'CX_NATIVE_PAR_PARK_FREE=2: a parked kept thread gave no arena chunk back (${g2})'
	assert g0 <= 0, 'CX_NATIVE_PAR_PARK_FREE=0 gave ${g0} chunks back: it is not the arm before'
	if os.user_os() != 'macos' {
		return
	}
	pk := npk_peak_mb(hm, out, rows)
	pk2 := npk_peak_mb('${hm} CX_NATIVE_PAR_PARK_FREE=2', out, rows)
	pk0 := npk_peak_mb('${hm} CX_NATIVE_PAR_PARK_FREE=0', out, rows)
	pp := npk_peak_mb('${hm} CX_NATIVE_PAR_POOL=0', out, rows)
	println('native_par_park_free: peak ${pk:.2f} MB, ${pk2:.2f} MB with CX_NATIVE_PAR_PARK_FREE=2, ${pk0:.2f} MB with CX_NATIVE_PAR_PARK_FREE=0, ${pp:.2f} MB with CX_NATIVE_PAR_POOL=0')
	assert pk > 0 && pk0 > 0 && pp > 0, 'a peak run failed'
	// the teeth: the arm before holds one page of each chunk the default gave back
	pg := os.page_size()
	expect := f64(g1) * f64(pg) / 1048576.0
	if expect >= 0.25 {
		assert pk0 >= pk + 0.6 * expect, 'CX_NATIVE_PAR_PARK_FREE=0 peaks ${pk0:.2f} MB vs ${pk:.2f} MB, needs ${0.6 * expect:.2f} MB over (${g1} chunks x ${pg / 1024} KB = ${expect:.2f} MB): the read has no teeth here'
		println('native_par_park_free: teeth asserted: ${g1} chunks x ${pg / 1024} KB = ${expect:.2f} MB, CX_NATIVE_PAR_PARK_FREE=0 over the default by ${pk0 - pk:.2f} MB (needs ${0.6 * expect:.2f})')
	} else {
		println('native_par_park_free: teeth not asserted: ${g1} chunks x ${pg / 1024} KB = ${expect:.2f} MB is under the read\'s spread (CX_NATIVE_PAR_PARK_FREE=0 over the default by ${pk0 - pk:.2f} MB)')
	}
	if w < 8 {
		return
	}
	assert pk <= pp + 0.8, 'the parked kept threads hold memory under the join: peak ${pk:.2f} MB vs ${pp:.2f} MB with CX_NATIVE_PAR_POOL=0'
}
