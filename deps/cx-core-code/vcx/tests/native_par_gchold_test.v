module main

import os
import testenv

// native_par_gchold_test.v — https://github.com/cx-home/cx-private/issues/2119
// S8 (collector deferral): a collection stops every thread, and mandelbrot's
// rows in ONE [par] call (cx-examples PR 429's run.cx) took one inside the
// call at 2,000 with its workers stopped 0.33-0.64 ms (VGC_GCTRACE=2 on box-p /
// box-2: '[gc 0] … threads=12..20'). Now a [par] bytes call holds the
// collector's trigger CX_NATIVE_PAR_GCHOLD MB (default 16) above the live heap
// while its workers run, and gives it back at the call's end. Read from an
// executable built `cx build --native --native-only` at 2,000 rows, stderr
// holding both traces in the order written: the '[gc N] marked=' lines
// between the call's 'native [par] loop, 2000 items' line and its 'loop on
// the kept threads' line are the collections inside the call — 0 held; and
// the whole run's collections: 0 held, >= 1 with CX_NATIVE_PAR_GCHOLD=0 (the
// arm before); both write the serial native loop's bytes (CX_NATIVE_PAR_BYTES=0).

const npg_program = '[?lib \'cx-stdlib/bytes\' as=bytes]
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

// npg_run runs CMD with its stdout to a file of DIR and its stderr to
// another: (exit code, bytes, stderr)
fn npg_run(dir string, name string, cmd string) (int, string, string) {
	ob := os.join_path(dir, '${name}.bin')
	oe := os.join_path(dir, '${name}.err')
	r :=
		os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('${cmd} >${os.quoted_path(ob)} 2>${os.quoted_path(oe)}')}")
	b := os.read_file(ob) or { '' }
	e := os.read_file(oe) or { '' }
	return r.exit_code, b, e
}

// npg_in_call counts the collections between the 2,000-row call's first and
// last line
fn npg_in_call(trace string) (int, bool) {
	return npg_in_call_n(trace, 2000)
}

// npg_in_call_n counts the collections between the ROWS-row call's first and
// last line
fn npg_in_call_n(trace string, rows int) (int, bool) {
	mut inside := false
	mut seen := false
	mut n := 0
	for l in trace.split_into_lines() {
		if l.starts_with('cx-native: native [par] loop, ${rows} items') {
			inside = true
			seen = true
		} else if l.starts_with('cx-native: [par] loop on the kept threads') {
			inside = false
		} else if inside && l.starts_with('[gc ') && l.contains('] marked=') {
			n++
		}
	}
	return n, seen
}

// npg_all counts the collections of the whole run
fn npg_all(trace string) int {
	return trace.split_into_lines().filter(it.starts_with('[gc ') && it.contains('] marked=')).len
}

fn test_no_collection_inside_a_par_bytes_call() {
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
	dir := os.join_path(os.temp_dir(), 'cx-npg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, npg_program) or { panic(err) }
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	// CX_NATIVE_PAR_SINK=0: the rows are values of the collector's heap, the
	// path this hold is for — written in place into one image (P7) they are
	// under the image's own hold whatever CX_NATIVE_PAR_GCHOLD says, and the
	// arm before has no collection to show on any box.
	// CX_GC_START_MB=0 on both arms: this reads the call's hold alone (G2's
	// run-start floor of 2 MB would cover a 2,000-row run by itself;
	// gc_start_floor_test reads that one)
	tr := 'CX_NATIVE_TRACE=1 VGC_GCTRACE=2 CX_NATIVE_PAR_SINK=0 CX_GC_START_MB=0'
	rc, nb, ne := npg_run(dir, 'held', 'env ${hm} ${tr} ${q} 2000')
	assert rc == 0, 'run: ${ne}'
	orc, ob, oe := npg_run(dir, 'off', 'env ${hm} ${tr} CX_NATIVE_PAR_GCHOLD=0 ${q} 2000')
	assert orc == 0, 'CX_NATIVE_PAR_GCHOLD=0 run: ${oe}'
	src, sb, se := npg_run(dir, 'serial', 'env ${hm} CX_NATIVE_PAR_BYTES=0 ${q} 2000')
	assert src == 0, 'serial arm: ${se}'
	n, seen := npg_in_call(ne)
	on, oseen := npg_in_call(oe)
	na := npg_all(ne)
	ona := npg_all(oe)
	println('native_par_gchold: 2000 rows in one [par] call: ${n} collections inside the call held, ${on} with CX_NATIVE_PAR_GCHOLD=0; in the whole run ${na} held, ${ona} with CX_NATIVE_PAR_GCHOLD=0')
	assert seen && oseen, 'no native [par] loop of 2000 items: ${ne.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	assert sb.len == 'P4\n2000 2000\n'.len + 2000 * 2000 / 8, 'serial bytes: ${sb.len}'
	assert nb == sb, 'held bytes (${nb.len}) differ from the serial native loop\'s (${sb.len})'
	assert ob == sb, 'CX_NATIVE_PAR_GCHOLD=0 bytes (${ob.len}) differ from the serial native loop\'s (${sb.len})'
	// The arm before collects for the call's garbage on every box, but WHERE
	// depends on the box: inside the call on box-p (threads=12), at its end on
	// box-1 (12 workers each stay under the first cycle's 1 MB accounting flush,
	// so the cycle runs after the join, threads=1). So the teeth are the whole
	// run: >= 1 with CX_NATIVE_PAR_GCHOLD=0; held, none inside the call.
	assert ona >= 1, 'CX_NATIVE_PAR_GCHOLD=0 took no collection in the run (${ona}): the read has no teeth here'
	assert n == 0, '${n} collections inside the [par] bytes call with the trigger held'
	// the hold moves the call's collection to the call's end and charges the
	// call's bytes there (native_par_gc_release): never more collections in
	// the run than the arm before takes
	assert na <= ona, '${na} collections in the run with the trigger held, ${ona} with CX_NATIVE_PAR_GCHOLD=0'
}

// G1 (https://github.com/cx-home/cx-private/issues/2119, design-private2119c
// 13:38 ET 12-05): the hold covers the 16,000-row call too. Its rows are 32 MB
// of 2,001-byte values (2,048-byte class): a 16 MB hold let one collection
// start inside the call with its workers stopped (box-p, the bar program at
// core a183592f0: 2 collections in the run held 16, 1 held 48, 3 with
// CX_NATIVE_PAR_GCHOLD=0); the run-wide VGC_NEXT_GC_MB=48 read 470.95 vs
// 473.69 ms with the peak unchanged (45.7 MB, d2119/split1.rc). Now none
// starts inside the call at the default hold.
//
// The held arm is read at 12,000 rows, the arm before at 16,000 (RULING
// design-private2119g 18:20 / 18:25 ET 12-05; box-2, 28 workers, stack3
// db95a1d3f). The hold is a fixed 48 MB and a call on this path allocates
// about 1.5 times its rows: the 16,000-row call (32 MB of rows) sits at the
// hold's edge — it fits with 18 workers (box-p) and not with 28 (box-2: '[gc 0]
// marked=28MB … threads=29' inside the held call, every run), so the 48 MB
// default's limit on the non-sink path is a box of about 20 workers at 16,000
// rows. 14,000 rows fit at 28 workers; 12,000 (18 MB of rows) leave 20 MB of
// room on any box of 32 workers or fewer. The arm before cannot be read at
// 12,000: the collector sees a thread's allocation in 1 MB batches, so with
// no hold the first collection comes only after about one MB a worker — at 28
// workers it starts inside the 16,000-row call (every run), inside the
// 14,000-row call in 1 run of 2 and after the 12,000-row call (2 of 2). The
// bar program's rows go the sink path (P7), under the image's own hold.
const npg_big_rows = 12000
const npg_teeth_rows = 16000

fn test_no_collection_inside_a_big_par_bytes_call() {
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
	dir := os.join_path(os.temp_dir(), 'cx-npg16-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	hm := 'HOME=${os.quoted_path(dir)}'
	prog := os.join_path(dir, 'mb.cx')
	os.write_file(prog, npg_program) or { panic(err) }
	out := os.join_path(dir, 'mb')
	b :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env ${hm} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 64")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	q := os.quoted_path(out)
	// CX_NATIVE_PAR_SINK=0: the rows are values of the collector's heap, the
	// path this hold is for — written in place into one image (P7) they are
	// under the image's own hold whatever CX_NATIVE_PAR_GCHOLD says, and the
	// arm before has no collection to show on any box
	tr := 'CX_NATIVE_TRACE=1 VGC_GCTRACE=2 CX_NATIVE_PAR_SINK=0'
	rows := npg_big_rows
	trows := npg_teeth_rows
	rc, nb, ne := npg_run(dir, 'heldbig', 'env ${hm} ${tr} ${q} ${rows}')
	assert rc == 0, 'run: ${ne}'
	src, sb, se := npg_run(dir, 'offbig', 'env ${hm} ${tr} CX_NATIVE_PAR_GCHOLD=0 ${q} ${rows}')
	assert src == 0, 'CX_NATIVE_PAR_GCHOLD=0 run: ${se}'
	orc, ob, oe := npg_run(dir, 'offteeth', 'env ${hm} ${tr} CX_NATIVE_PAR_GCHOLD=0 ${q} ${trows}')
	assert orc == 0, 'CX_NATIVE_PAR_GCHOLD=0 run of ${trows} rows: ${oe}'
	n, seen := npg_in_call_n(ne, rows)
	sn, sseen := npg_in_call_n(se, rows)
	on, oseen := npg_in_call_n(oe, trows)
	println('native_par_gchold: ${rows} rows in one [par] call: ${n} collections inside the call held, ${sn} with CX_NATIVE_PAR_GCHOLD=0 (${on} inside its ${trows}-row call); in the whole run ${npg_all(ne)} held, ${npg_all(se)} with CX_NATIVE_PAR_GCHOLD=0')
	assert seen && sseen, 'no native [par] loop of ${rows} items: ${ne.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	assert oseen, 'no native [par] loop of ${trows} items: ${oe.split_into_lines().filter(it.contains('par]')).join(' | ')}'
	assert nb.len == 'P4\n${rows} ${rows}\n'.len + rows * rows / 8, 'held bytes: ${nb.len}'
	assert nb == sb, 'held bytes (${nb.len}) differ from CX_NATIVE_PAR_GCHOLD=0\'s (${sb.len})'
	assert ob.len == 'P4\n${trows} ${trows}\n'.len + trows * trows / 8, 'CX_NATIVE_PAR_GCHOLD=0 bytes at ${trows} rows: ${ob.len}'
	assert on >= 1, 'CX_NATIVE_PAR_GCHOLD=0 took no collection inside the ${trows}-row call (${on}): the read has no teeth here'
	assert n == 0, '${n} collections inside the ${rows}-row [par] bytes call with the trigger held'
}
