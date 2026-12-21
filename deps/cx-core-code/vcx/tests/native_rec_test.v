module main

import os
import testenv

// native_rec_test.v — cx-private#2068: a program built with `cx build --native`
// links each unit the image holds from the record the training run wrote for
// it (the unit's key and its call metadata: answer shape, free names, host
// sites), without generating the unit's C source at its first call. The
// source was generated only to be hashed into the key and to collect that
// metadata; for n-body it was about 0.7 MB of the eval thread's start-up
// allocation, past the collector's first flush (https://github.com/cx-home/v/issues/76).
// Under CX_NATIVE_TRACE=1 an executable that generates a unit's source says
// `cx-native: gen <name>/<arity>`; one that takes a record says
// `cx-native: rec <key>`.

fn rec_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn rec_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-rec-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn run_in(dir string, cmd string) os.Result {
	return os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${cmd}')
}

// n-body (bench/game) built --native: at N=1 every unit it links comes from its
// record, none is generated, and its answers are the walker's at N=1 and 1000.
fn test_n_body_built_native_links_its_units_from_records() {
	if !rec_kit() {
		return
	}
	cx := testenv.cx_bin()
	game := os.join_path(@VMODROOT, '..', 'bench', 'game')
	dir := rec_dir('nb')
	defer {
		os.rmdir_all(dir) or {}
	}
	for f in ['n-body.cx', 'n-body.run.cx'] {
		os.cp(os.join_path(game, f), os.join_path(dir, f)) or { panic(err) }
	}
	b := run_in(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all n-body.run.cx -o nb -- 1000')
	assert b.exit_code == 0, 'n-body builds --native: ${b.output}'
	// CX_CONST_FOLD=0: OUT evaluates its consts, as the training run did — the
	// planets const's five calls of the body def take body's unit from its
	// record too. By default OUT binds the carried planets (code/const_fold.v,
	// https://github.com/cx-home/cx-core-code/issues/268) and never calls
	// body; it still generates nothing.
	r := run_in(dir, 'CX_CONST_FOLD=0 CX_NATIVE_TRACE=1 ./nb 1')
	assert r.exit_code == 0, 'n-body runs: ${r.output}'
	lines := r.output.split_into_lines()
	gens := lines.filter(it.starts_with('cx-native: gen '))
	recs := lines.filter(it.starts_with('cx-native: rec '))
	println('native_rec: n-body N=1 — ${recs.len} units from records, ${gens.len} generated')
	assert gens.len == 0, 'n-body generated ${gens.len} unit sources at run time: ${gens.join(' | ')}'
	assert recs.len >= 3, 'n-body took its units from records: ${recs.len}'
	rf := run_in(dir, 'CX_NATIVE_TRACE=1 ./nb 1')
	assert rf.exit_code == 0, 'n-body runs with its carried consts: ${rf.output}'
	fl := rf.output.split_into_lines()
	assert fl.filter(it.starts_with('cx-native: gen ')).len == 0, 'n-body with its carried consts generated unit sources at run time: ${rf.output}'
	assert fl.filter(it.starts_with('cx-native: rec ')).len >= 2, 'n-body with its carried consts took its units from records: ${rf.output}'
	for n in ['1', '1000'] {
		w := run_in(dir, '${os.quoted_path(cx)} --allow-all n-body.run.cx ${n}')
		o := run_in(dir, './nb ${n}')
		assert w.exit_code == 0 && o.exit_code == 0, 'both run at N=${n}: ${w.output} ${o.output}'
		assert o.output == w.output, 'the executable answers as the walker at N=${n}'
	}
}

// pi-digits (bench/game) built --native: its top-level form, the spigot
// inlined, has [cast N :bigint], a [?loop]'s opaque entry length and
// [continue] and bigint operators answering opaque numbers — no record was
// written for such a unit, so the executable generated its C source at every
// start (https://github.com/cx-home/cx-private/issues/2052: 140 of the 231
// pages carved at N=1, 7.86 MB peak at N=1 vs Go's 4.47 MB). At N=1 every
// unit comes from its record, and the answers are the walker's.
fn test_pi_digits_built_native_links_its_units_from_records() {
	if !rec_kit() {
		return
	}
	cx := testenv.cx_bin()
	game := os.join_path(@VMODROOT, '..', 'bench', 'game')
	dir := rec_dir('pd')
	defer {
		os.rmdir_all(dir) or {}
	}
	for f in ['pi-digits.cx', 'pi-digits.run.cx'] {
		os.cp(os.join_path(game, f), os.join_path(dir, f)) or { panic(err) }
	}
	b := run_in(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all pi-digits.run.cx -o pd -- 1000')
	assert b.exit_code == 0, 'pi-digits builds --native: ${b.output}'
	r := run_in(dir, 'CX_NATIVE_TRACE=1 ./pd 1')
	assert r.exit_code == 0, 'pi-digits runs: ${r.output}'
	lines := r.output.split_into_lines()
	gens := lines.filter(it.starts_with('cx-native: gen '))
	recs := lines.filter(it.starts_with('cx-native: rec '))
	println('native_rec: pi-digits N=1 — ${recs.len} units from records, ${gens.len} generated')
	assert gens.len == 0, 'pi-digits generated ${gens.len} unit sources at run time: ${gens.join(' | ')}'
	assert recs.len >= 1, 'pi-digits took its units from records: ${recs.len}'
	for n in ['1', '300'] {
		w := run_in(dir, '${os.quoted_path(cx)} --allow-all pi-digits.run.cx ${n}')
		o := run_in(dir, './pd ${n}')
		assert w.exit_code == 0 && o.exit_code == 0, 'both run at N=${n}: ${w.output} ${o.output}'
		assert o.output == w.output, 'the executable answers as the walker at N=${n}'
	}
}

// A record is taken only for the shapes it was written for: a def trained on
// ints and called on floats in OUT generates (or runs off native) as before,
// and answers as the walker.
fn test_a_record_is_taken_only_for_its_shapes() {
	if !rec_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := rec_dir('shape')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := "[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/strings' as=str]\n" +
		'[?def total (\$n \$k) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [* \$i \$k]]]]]]]\n' +
		'[?def go (\$n) [?let [= \$a [\$total \$n 3]] [= \$b [?if [> \$n 100] [then [\$total \$n 1.5e0]] [else 0]]] [\$str:format "{}\\n{}\\n" (\$a, \$b)]]]\n' +
		'[?do [\$io:write-file "/dev/stdout" [\$go [\$str:to-int [\$nth [\$env:argv] 2]]]] [\$env:exit 0]]\n'
	os.write_file(os.join_path(dir, 'p.cx'), src) or { panic(err) }
	b := run_in(dir, '${os.quoted_path(cx)} build --native --allow-all p.cx -o p -- 10')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	w := run_in(dir, '${os.quoted_path(cx)} --allow-all p.cx 1000')
	o := run_in(dir, './p 1000')
	assert w.exit_code == o.exit_code, 'exit codes match: ${w.output} / ${o.output}'
	assert o.output == w.output, 'the executable answers as the walker'
}

// A unit whose host sites include a step of an opaque value (`$r.rem`: a
// 'path' site) had no record, and a def whose generation the training run
// refused had none either — a built program generated both again at every
// start: the first to hash it into the key the image already holds, the second
// up to the same refusal (https://github.com/cx-home/cx-core-code/issues/268:
// reverse-complement as cx-examples main ports it — its top-level form reads
// `$r.rem` / `$r.pending` of the map its letters def answers, and letters/4 is
// refused at its [?if] — idles at 8,160 KB with the native tier on and 6,240
// with it off, box-2 arm64). walk/4 below is that letters def in small, the
// top-level form its caller; pick/3 is a def the generator refuses for good
// (its [?if] answers a record beside an opaque number — walk/4's own [?if] is
// native code since native_if_shapes_test): built --native, the executable
// generates no unit source at run time and answers as the walker.
fn test_a_path_site_and_a_refused_def_are_read_from_records() {
	if !rec_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := rec_dir('path')
	defer {
		os.rmdir_all(dir) or {}
	}
	src := r"[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/bytes' as=bytes]
[?def part impure ($out $rem $text $pending)
  [?let [= $_ [$io:write-string $out $text]] {rem: [+ $rem [$str:length $text]], pending: $pending}]]
[?def walk impure ($in $out $size $text)
  [?if [> [$str:count $text '>'] 0]
    [then [$part $out 0 [$str:slice $text 1 2] [$str:slice $text 3 [$str:length $text]]]]
    [else [?let [= $next [$bytes:to-string-utf8 [$io:read-bytes $in $size]]]
            [?if [= [$str:length $next] 0]
              [then [$part $out 0 $text '']]
              [else [?let [= $r [$walk $in $out $size $next]]
                      [$part $out $r.rem $text $r.pending]]]]]]]]
[?def pick impure ($out $n $text)
  [?let [= $_ [$io:write-string $out $text]]
    [?if [> $n 2] [then {rem: $n, big: [cast $n :bigint]}] [else [cast $n :bigint]]]]]
[?do [?let [= $in [$io:open '/dev/stdin' 'r']] [= $out [$io:open '/dev/stdout' 'w']]
           [= $r [$walk $in $out 4 'ab']]
           [= $k [$pick $out 1 '-']]
           [= $t [?if [= $r.rem 0] [then null] [else [$io:write-string $out 'x']]]]
       [$io:close $out]]
     [$env:exit 0]]
"
	os.write_file(os.join_path(dir, 'p.cx'), src) or { panic(err) }
	os.write_file(os.join_path(dir, 'in.txt'), 'abcdefgh>ijkl\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'in2.txt'), 'abcdefghijklmnopqrstuvw\n') or { panic(err) }
	b := run_in(dir, '${os.quoted_path(cx)} build --native --allow-all p.cx -o p < in.txt')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	r := run_in(dir, 'CX_NATIVE_TRACE=1 ./p < in.txt 2>&1')
	assert r.exit_code == 0, 'the executable runs: ${r.output}'
	lines := r.output.split_into_lines()
	gens := lines.filter(it.starts_with('cx-native: gen '))
	println('native_rec: path site + refused def — ${gens.len} generated, ${lines.filter(it.starts_with('cx-native: rec ')).len} rec lines')
	assert gens.len == 0, 'the executable generated ${gens.len} unit sources at run time: ${gens.join(' | ')}'
	assert lines.any(it.starts_with('cx-native: rec refused pick/3')), 'pick/3 is declined from its record: ${r.output}'
	// the A/B arm: without refused records the def is generated again, as before
	ab := run_in(dir, 'CX_NATIVE_REFREC=0 CX_NATIVE_TRACE=1 ./p < in.txt 2>&1')
	assert ab.exit_code == 0, 'the executable runs with CX_NATIVE_REFREC=0: ${ab.output}'
	assert ab.output.split_into_lines().any(it.starts_with('cx-native: gen pick/3')), 'CX_NATIVE_REFREC=0 generates pick/3 as before: ${ab.output}'
	for f in ['in.txt', 'in2.txt'] {
		w := run_in(dir, '${os.quoted_path(cx)} --allow-all p.cx < ${f}')
		o := run_in(dir, './p < ${f}')
		assert w.exit_code == 0 && o.exit_code == 0, 'both run on ${f}: ${w.output} ${o.output}'
		assert o.output == w.output, 'the executable answers as the walker on ${f}'
	}
}
