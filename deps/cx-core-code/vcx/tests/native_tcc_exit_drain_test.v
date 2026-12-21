module main

import os
import time
import testenv

// native_tcc_exit_drain_test.v — cx-private#2089: a cx process whose program
// ends while its run-time tier still has tcc builds in flight left each
// build's <key>.<pid>.c (and the signed <key>.<pid>.tcc.dylib) in the cache,
// and its tcc.exe children ran on as orphans, signing libraries nobody
// would load (cx-private#2088's bar run: 21 sources left by 6 processes; the
// three check-fixture-shard-manifest scripts: 7 each). The bar: when such a
// program ends, the cache holds no <key>.<pid>.* file of the process and no
// tcc child of it is alive 2 s after its exit.
//
// The program turns 7 defs hot (each past the tier's 64 runs, so up to 7
// background builds start) and ends right after. The `codesign` stand-in of
// native_tcc_sign_bound_test holds each signature 0.3 s (one real signature
// at a time), so the builds are still in flight when the program ends.

const drain_defs = 7

// calls of each def, well past the tier's 64 runs: on core 0db52887, 70 calls
// started no tcc build at all (no cache, no signature); 300 start all 7
const drain_calls = 300

fn drain_program() string {
	mut s := []string{}
	for k in 1 .. drain_defs + 1 {
		s << '[?def f${k} (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i ${k}]]]]]'
	}
	mut calls := []string{}
	for k in 1 .. drain_defs + 1 {
		calls << '[\$f${k} \$i]'
	}
	s << '[?def go (\$m) [?reduce [\$range 1 \$m] [using [?fn (\$acc \$i) [+ \$acc ${calls.join(' ')}]]] [init 0]]]'
	s << '[\$go ${drain_calls}]'
	return s.join('\n')
}

const drain_codesign = '#!/bin/sh
d="\$CX_SIGN_PROBE"
echo "\$*" >> "\$d/calls"
sleep 0.3
/usr/bin/perl -e \'use Fcntl ":flock"; open(my \$f, ">>", shift) or die; flock(\$f, LOCK_EX) or die; exit(system(@ARGV) >> 8)\' "\$d/real.lock" /usr/bin/codesign "\$@"
'

fn drain_tcc_in_tree() bool {
	if os.user_os() != 'macos' {
		println('skip: tcc signs its libraries on macOS only')
		return false
	}
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	if !os.exists(os.join_path(d, 'tcc.exe')) || !os.exists(os.join_path(d, 'lib', 'libtcc1.a')) {
		println('skip: no tcc beside the pinned v (${d})')
		return false
	}
	return true
}

fn test_a_program_that_ends_with_tcc_builds_in_flight_leaves_no_temp_file_and_no_tcc_child() {
	if !drain_tcc_in_tree() {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_ndrain_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	home := os.join_path(root, 'home')
	probe := os.join_path(root, 'probe')
	fbin := os.join_path(root, 'bin')
	for d in [home, probe, fbin] {
		os.mkdir_all(d) or { panic(err) }
	}
	os.write_file(os.join_path(fbin, 'codesign'), drain_codesign) or { panic(err) }
	os.chmod(os.join_path(fbin, 'codesign'), 0o755) or { panic(err) }
	pf := os.join_path(root, 'p.cx')
	os.write_file(pf, drain_program()) or { panic(err) }
	cache := os.join_path(home, '.cache', 'cx-native')
	mut p := os.new_process(testenv.cx_bin())
	p.set_args([pf])
	mut env := os.environ()
	env.delete('CX_NATIVE_TCC')
	env.delete('CX_NATIVE')
	env.delete('XDG_CACHE_HOME')
	env['HOME'] = home
	env['CX_SIGN_PROBE'] = probe
	env['PATH'] = fbin + ':' + (env['PATH'] or { '/usr/bin:/bin' })
	env['CX_NATIVE_TRACE'] = '1'
	p.set_environment(env)
	p.set_redirect_stdio()
	t0 := time.now()
	p.run()
	pid := p.pid
	// the answer has no newline of its own: the trace lines start on a line
	// of theirs
	out := p.stdout_slurp() + '\n' + p.stderr_slurp()
	p.wait()
	code := p.code
	p.close()
	ran := time.since(t0).milliseconds()
	time.sleep(2 * time.second)
	left := os.walk_ext(cache, '').map(os.file_name(it)).filter(it.contains('.${pid}.'))
	ps := os.execute('ps -A -o pid=,ppid=,command=')
	tccs := ps.output.split_into_lines().filter(it.contains('tcc.exe') && it.contains(root))
	calls := (os.read_file(os.join_path(probe, 'calls')) or { '' }).split_into_lines()
	// a build was in flight: it signed (it held a sign slot) or its files are
	// in the cache
	started := calls.len + os.walk_ext(cache, '').map(os.file_name(it)).filter(it.ends_with('.c') || it.contains('.tcc.')).len
	println('native_tcc_exit_drain: pid ${pid} rc ${code} in ${ran} ms, ${started} build traces (signatures + cache files), ${calls.len} signatures, left in the cache ${left}, tcc alive 2 s after ${tccs.len}')
	assert code == 0, 'the program ran: ${out}'
	mut want := i64(0)
	for k in 1 .. drain_defs + 1 {
		for i in 1 .. drain_calls + 1 {
			want += i64(k) * i64(i) * i64(i + 1) / 2
		}
	}
	assert out.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == want.str(), 'the program answered ${out}'
	// libtcc in cx builds a unit in memory (cx-private#2088): no file and no
	// tcc child can outlive the process, so a build in flight is not needed
	// for the litter asserts below; the tcc.exe build must have started one
	mem := os.exists(os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty',
		'tcc', 'lib', 'libtcc.a'))
	if !mem {
		assert started > 0, 'the tier started a tcc build before the program ended: ${out}'
	}
	assert left.len == 0, 'no <key>.${pid}.* file of the ended process stays in the cache: ${left}'
	assert tccs.len == 0, 'no tcc child of the ended process is alive 2 s after its exit: ${tccs}'
}
