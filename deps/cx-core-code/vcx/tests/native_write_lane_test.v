module main

import os
import time
import testenv

// native_write_lane_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta writes its 25,000,000-letter
// output a line at a time: 4.17 million [$io:write-string] calls, each a line native code built). A native site
// that calls the io module's write-string or write-line — a def that only forwards its two parameters to its
// native — asked the def's call through the general path of an effect site: a node list for the two arguments, a
// copy of the line out of the call's arena, a copy of the run's env, the closure's call, and in the io pack the
// name tested against both capability lists and the match's arms before its own (box-2 sample of fasta 25M on
// cx-core-code ead3afa1: 627 of 2,266 samples under the three write sites, 55 of them in the write itself).
// native_host_write asks the native directly over the line where it lies (CX_NATIVE_WLANE=0: off).
//
// The bars: the outputs equal the walker's with the lane on and off (native-made lines of every length, the empty
// text, a non-ASCII one, write-line, a write on a closed handle: its err the def's answer), and 3,000,000 written
// lines take at most wl_ratio_pct % of the time the same OUT takes with the lane off.

const wl_lines_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?const text \'aébcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/\']
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i)
           [\$io:write-string \$out [\$concat [\$str:slice \$text 1 [% \$i 62]] "\\n"]]]] [init null]]
         [\$io:write-string \$out ""]
         [?reduce [\$range 1 3] [using [?fn (\$_ \$i)
           [\$io:write-line \$out [\$str:slice \$text [+ \$i 1] [+ \$i 4]]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$write "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

// a write on a closed handle: the err is the fold's answer at its first step, and the def's
const wl_closed_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?const text \'abcdefghijklmnopqrstuvwxyz\']
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [\$io:write-string \$out [\$concat [\$str:slice \$text 1 \$n] "\\n"]]
         [\$io:close \$out]
         [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i)
           [\$io:write-string \$out [\$concat [\$str:slice \$text 1 \$i] "\\n"]]]] [init null]]]]]
[\$write [\$nth [\$env:argv] 3] [\$str:to-int [\$nth [\$env:argv] 2]]]
'

const wl_cost_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?const text \'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGGGAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAGTTCGAGA\']
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i)
           [\$io:write-string \$out [\$concat [\$str:slice \$text [+ 1 [% \$i 20]] [+ 60 [% \$i 20]]] "\\n"]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$write "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

const wl_small = 200
const wl_mid = 20000
const wl_large = 3000000
const wl_ratio_pct = 80

fn wl_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make build-vcx-kit)')
		return false
	}
	return true
}

fn wl_build(dir string, name string, prog string, args string) string {
	cx := testenv.cx_bin()
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	out := os.join_path(dir, name)
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- ${args} > /dev/null')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	return out
}

// wl_run: OUT's output for N under ENV, and its fastest wall time of three in ms
fn wl_run(dir string, out string, env string, n int) (string, i64) {
	so := os.join_path(dir, 'out-${os.base(out)}-${n}.txt')
	mut best := i64(max_i64)
	for _ in 0 .. 3 {
		t0 := time.sys_mono_now()
		r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top ${env} ${os.quoted_path(out)} ${n} > ${os.quoted_path(so)}')
		d := i64(time.sys_mono_now() - t0) / 1_000_000
		assert r.exit_code == 0, '${out} ${n} ${env}: exits ${r.exit_code}: ${r.output}'
		assert !r.output.contains('cx-native: fell back'), '${out} ${n} ${env}: ${r.output}'
		if d < best {
			best = d
		}
	}
	return os.read_file(so) or { '' }, best
}

fn wl_walker(dir string, name string, args string) os.Result {
	cx := testenv.cx_bin()
	p := os.join_path(dir, name + '.cx')
	return os.execute('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} ${args}')
}

fn test_native_written_lines_are_the_walkers() {
	if !wl_cc() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-wlane-a-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lines := wl_build(dir, 'lines', wl_lines_program, '${wl_small}')
	w := wl_walker(dir, 'lines', '${wl_small}')
	assert w.exit_code == 0, 'walker: ${w.output}'
	assert w.output.contains('aébc\n') && w.output.ends_with('cdef\n'), 'walker: not the lines meant'
	on, _ := wl_run(dir, lines, 'CX_NATIVE_WLANE=1', wl_small)
	assert on == w.output, 'lines ${wl_small}: the native output differs from the walker\'s'
	off, _ := wl_run(dir, lines, 'CX_NATIVE_WLANE=0', wl_small)
	assert off == w.output, 'lines ${wl_small}, lane off: the native output differs from the walker\'s'
}

fn test_a_native_write_on_a_closed_handle_answers_the_walkers_err() {
	if !wl_cc() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-wlane-c-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	f := os.join_path(dir, 'closed.txt')
	closed := wl_build(dir, 'closed', wl_closed_program, '5 ${os.quoted_path(f)}')
	w := wl_walker(dir, 'closed', '5 ${os.quoted_path(f)}')
	assert w.output.contains('CXER3409'), 'walker: not the closed handle\'s err: ${w.output}'
	wf := os.read_file(f) or { '' }
	assert wf == 'abcde\n', 'walker: the file holds ${wf}'
	mut outs := []string{}
	for env in ['CX_NATIVE_WLANE=1', 'CX_NATIVE_WLANE=0'] {
		os.rm(f) or {}
		r := os.execute('env HOME=${os.quoted_path(dir)} ${env} ${os.quoted_path(closed)} 5 ${os.quoted_path(f)}')
		// the err's position is left out of the walker's side: the OUT names the
		// write's own call, the walker the fold around it, with the lane and without
		assert r.exit_code == w.exit_code && wl_no_at(r.output) == wl_no_at(w.output), 'closed, ${env}: exits ${r.exit_code} with ${r.output}; the walker ${w.exit_code} with ${w.output}'
		nf := os.read_file(f) or { '' }
		assert nf == wf, 'closed, ${env}: the file holds ${nf}'
		outs << r.output
	}
	assert outs[0] == outs[1], 'closed: the lane answers ${outs[0]}, the general path ${outs[1]}'
}

// wl_no_at: S without its err's ` at='L:C'` attribute
fn wl_no_at(s string) string {
	i := s.index(" at='") or { return s }
	j := s.index_after("'", i + 5) or { return s }
	return s[..i] + s[j + 1..]
}

fn test_a_native_written_line_costs_its_write() {
	if !wl_cc() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-wlane-t-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cost := wl_build(dir, 'cost', wl_cost_program, '${wl_small}')
	w := wl_walker(dir, 'cost', '${wl_small}')
	assert w.exit_code == 0, 'walker: ${w.output}'
	s, _ := wl_run(dir, cost, 'CX_NATIVE_WLANE=1', wl_small)
	assert s == w.output, 'cost ${wl_small}: the native output differs from the walker\'s'
	// the two outputs at a size a file holds lightly, then the times with the output dropped (a 183 MB file
	// written on a loaded box costs more than the calls timed): off, on, off, on, each the fastest of three
	lon, _ := wl_run(dir, cost, 'CX_NATIVE_WLANE=1', wl_mid)
	loff, _ := wl_run(dir, cost, 'CX_NATIVE_WLANE=0', wl_mid)
	assert lon.len == 61 * wl_mid && lon == loff, 'cost ${wl_mid}: ${lon.len} bytes, the lane off ${loff.len}'
	mut ton := i64(max_i64)
	mut toff := i64(max_i64)
	for _ in 0 .. 2 {
		t0 := wl_time(cost, 'CX_NATIVE_WLANE=0', wl_large)
		if t0 < toff {
			toff = t0
		}
		t1 := wl_time(cost, 'CX_NATIVE_WLANE=1', wl_large)
		if t1 < ton {
			ton = t1
		}
	}
	assert ton * 100 <= toff * wl_ratio_pct, '${wl_large} native-made lines written take ${ton} ms, ${toff} ms with CX_NATIVE_WLANE=0 (the bar: ${wl_ratio_pct} %)'
}

// wl_time: OUT's fastest wall time of three for N lines under ENV, its output dropped, in ms
fn wl_time(out string, env string, n int) i64 {
	mut best := i64(max_i64)
	for _ in 0 .. 3 {
		t0 := time.sys_mono_now()
		r := os.execute('env CX_NATIVE_STRICT=top ${env} ${os.quoted_path(out)} ${n} > /dev/null')
		d := i64(time.sys_mono_now() - t0) / 1_000_000
		assert r.exit_code == 0 && !r.output.contains('cx-native: fell back'), '${out} ${n} ${env}: exits ${r.exit_code}: ${r.output}'
		if d < best {
			best = d
		}
	}
	return best
}
