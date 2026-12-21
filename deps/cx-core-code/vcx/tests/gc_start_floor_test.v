module main

import os
import testenv

// gc_start_floor_test.v — https://github.com/cx-home/cx-private/issues/2119 G2
// (design-private2119c 14:30 ET 12-05) and G2' (RULING design-private2119g
// 18:14 ET 12-05): the run starts with the collector's trigger floored
// CX_GC_START_MB (default 2) above the live heap. The collector's own first
// trigger is 256 KB of headroom, so the ORIGINAL mandelbrot program
// (cx-examples' mandelbrot.cx + run.cx: [$bytes:concat] over a spliced [par]
// map of rows, written with [$io:write-file-bytes]) took 2 collections in a
// 2,000-row run (box-p read1.rc: '2 collections, pauses 848 us' of a 10.6 ms
// run; the same-algorithm Go program's minimum heap goal is 4 MB and it takes
// none). Read from an executable built `cx build --native --native-only`: the
// '[gc N] marked=' lines of VGC_GCTRACE=2 in a 2,000-row run — 0 by default,
// >= 1 with CX_GC_START_MB=0 (the arm before); the bytes are equal; the peak
// is not worse (the lower of two /usr/bin/time -l reads each, within 0.5 MB).
//
// G2': the floor is 2 MB, not the 4 it was first built with. A program of
// MANY [par] calls carries the floor over its calls until its first
// collection: 8 calls of 256 rows at 2,000, each call's rows written and dead
// at once, peaked 12.9-13.1 MB at 4 against 9.4 with CX_GC_START_MB=0 and
// 10.4-10.9 on the build before the floor; at 2 it reads 10.6-10.7 (box-p
// g2q.log; box-2, 28 workers: 10.7 at 2, 12.4 at 4, 10.8 at 0). The original
// program's 2,000-row run allocates between 1 and 2 MB the collector sees: 0
// collections at 2, 3 and 4, 1 at 1, 2 at 0 (both boxes). The other arm of the
// ruling — the floor ends at the first [par] call's release — was built and
// read (cx-core-code pp2119-p6d/g2p2 899c8ce2f): the original run was back at
// 2 collections, so it is not here. Read here: that many-calls program's peak
// is within 1.9 MB of the CX_GC_START_MB=0 arm's (macOS; CX_GC_START_MB=4,
// the floor as first built, is printed beside it), the bytes equal.

const gsf_lib = '[?lib \'cx-stdlib/bytes\' as=bytes]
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

const gsf_run = '[?lib \'./mandelbrot.cx\' as=s]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?do [\$io:write-file-bytes "/dev/stdout" [\$s:main [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
'

// gsf_run_out runs CMD with its stdout to a file of DIR and its stderr to
// another: (exit code, bytes, stderr)
fn gsf_run_out(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// gsf_collections counts the collections of the whole run
fn gsf_collections(trace string) int {
	return trace.split_into_lines().filter(it.starts_with('[gc ') && it.contains('] marked=')).len
}

// gsf_peak_mb: the lower peak of two runs (a peak is a high-water mark: the
// lower run is the arm's own), in MB; -1 when a run fails
fn gsf_peak_mb(dir string, env string, out string, rows int) f64 {
	mut lo := 1.0e9
	for _ in 0 .. 2 {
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

fn test_a_2000_row_run_takes_no_collection() {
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
	dir := os.join_path(os.temp_dir(), 'cx-gsf-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	os.write_file(os.join_path(dir, 'mandelbrot.cx'), gsf_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), gsf_run) or { panic(err) }
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' sh -c ${os.quoted_path('cd ${os.quoted_path(dir)} && env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o ${os.quoted_path(out)} -- 2000')}")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	rc, nb, ne := gsf_run_out(dir, 'on', 'env ${hm} VGC_GCTRACE=2 ${q} 2000')
	assert rc == 0, 'run: ${ne}'
	orc, ob, oe := gsf_run_out(dir, 'off', 'env ${hm} VGC_GCTRACE=2 CX_GC_START_MB=0 ${q} 2000')
	assert orc == 0, 'CX_GC_START_MB=0 run: ${oe}'
	n := gsf_collections(ne)
	on := gsf_collections(oe)
	mut pk := -1.0
	mut opk := -1.0
	if os.user_os() == 'macos' {
		pk = gsf_peak_mb(dir, hm, out, 2000)
		opk = gsf_peak_mb(dir, '${hm} CX_GC_START_MB=0', out, 2000)
	}
	println('gc_start_floor: 2000 rows, the original program: ${n} collections in the run, ${on} with CX_GC_START_MB=0; peak ${pk:.2f} MB, ${opk:.2f} MB with CX_GC_START_MB=0')
	assert nb.len == 'P4\n2000 2000\n'.len + 2000 * 2000 / 8, 'bytes: ${nb.len}'
	assert nb == ob, 'the bytes (${nb.len}) differ from CX_GC_START_MB=0\'s (${ob.len})'
	assert on >= 1, 'CX_GC_START_MB=0 took no collection in the run (${on}): the read has no teeth here'
	assert n == 0, '${n} collections in a 2000-row run with the start trigger floored (CX_GC_START_MB=0: ${on})'
	if pk > 0 && opk > 0 {
		assert pk <= opk + 0.5, 'the peak is worse with the start trigger floored: ${pk:.2f} MB vs ${opk:.2f} MB'
	}
}

// gsf_many: the mandelbrot rows written 256 rows a [par] call, each call's
// rows dead as soon as they are written (native_par_many_calls_test's shape)
const gsf_many = '[?lib \'./mandelbrot.cx\' as=s]
[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/bytes\' as=bytes]
[?def write-rows impure (\$out \$size \$from \$to)
  [\$io:write-bytes \$out [\$s:rows \$size \$from \$to]]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$out [\$io:open "/dev/stdout" "w"]]
           [= \$header [\$io:write-bytes \$out [\$bytes:from-string-utf8 [?str "P4\\n{\$n} {\$n}\\n"]]]]
           [= \$w [?for [in \$from [\$range 0 [- \$n 1] 256]]
                   [yield [\$write-rows \$out \$n \$from [\$min ([+ \$from 256], \$n)]]]]]
       [\$io:close \$out]]
     [\$env:exit 0]]
'

fn gsf_min(a f64, b f64) f64 {
	return if a < b { a } else { b }
}

fn test_a_program_of_many_calls_does_not_pay_for_the_floor() {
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
	dir := os.join_path(os.temp_dir(), 'cx-gsfm-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	os.write_file(os.join_path(dir, 'mandelbrot.cx'), gsf_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'many.cx'), gsf_many) or { panic(err) }
	out := os.join_path(dir, 'many')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' sh -c ${os.quoted_path('cd ${os.quoted_path(dir)} && env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all many.cx -o ${os.quoted_path(out)} -- 2000')}")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	rc, nb, ne := gsf_run_out(dir, 'm-on', 'env ${hm} VGC_GCTRACE=2 ${q} 2000')
	assert rc == 0, 'run: ${ne}'
	orc, ob, oe := gsf_run_out(dir, 'm-off', 'env ${hm} VGC_GCTRACE=2 CX_GC_START_MB=0 ${q} 2000')
	assert orc == 0, 'CX_GC_START_MB=0 run: ${oe}'
	krc, kb, ke := gsf_run_out(dir, 'm-keep', 'env ${hm} VGC_GCTRACE=2 CX_GC_START_MB=4 ${q} 2000')
	assert krc == 0, 'CX_GC_START_MB=4 run: ${ke}'
	assert nb.len == 'P4\n2000 2000\n'.len + 2000 * 2000 / 8, 'bytes: ${nb.len}'
	assert nb == ob && nb == kb, 'the arms write different bytes (${nb.len} / ${ob.len} / ${kb.len})'
	n := gsf_collections(ne)
	on := gsf_collections(oe)
	kn := gsf_collections(ke)
	if os.user_os() != 'macos' {
		println('gc_start_floor: 2000 rows in 8 [par] calls: ${n} collections, ${on} with CX_GC_START_MB=0, ${kn} with CX_GC_START_MB=4')
		// /usr/bin/time -l is macOS's
		return
	}
	pk := gsf_min(gsf_peak_mb(dir, hm, out, 2000), gsf_peak_mb(dir, hm, out, 2000))
	opk := gsf_peak_mb(dir, '${hm} CX_GC_START_MB=0', out, 2000)
	kpk := gsf_peak_mb(dir, '${hm} CX_GC_START_MB=4', out, 2000)
	println('gc_start_floor: 2000 rows in 8 [par] calls: ${n} collections, peak ${pk:.2f} MB; CX_GC_START_MB=0 ${on}, ${opk:.2f} MB; CX_GC_START_MB=4 ${kn}, ${kpk:.2f} MB')
	assert pk > 0 && opk > 0 && kpk > 0, 'a peak run failed'
	assert pk <= opk + 1.9, 'a program of many [par] calls carries the start floor: ${pk:.2f} MB vs ${opk:.2f} MB with CX_GC_START_MB=0 (CX_GC_START_MB=4: ${kpk:.2f} MB)'
}
