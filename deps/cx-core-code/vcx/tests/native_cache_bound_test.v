module main

import os
import time
import testenv

// native_cache_bound_test.v — https://github.com/cx-home/cx-core-code/issues/448:
// the native tier's on-disk cache (cx-native/) had no bound and nothing removed
// what a killed process left: box-2 held 428,424 entries, among them
// <key>.<pid>.c sources of processes long gone.
//
//   a — a run that compiles natively, and one whose compiler fails, leave no
//       <key>.<pid>.* behind once their builds settle
//   b — a run on a cache whose last sweep is over an hour old removes the
//       pid-named files older than an hour (a killed process's) and keeps a
//       fresh one (a build in flight) and the locks
//   c — the same run brings a cache filled past its bound (CX_NATIVE_CACHE_MAX)
//       back under it, the most recently used entries kept
//   d — a run on a cache swept within the hour starts no sweep

const cb_prog = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{one: [\$go 200]}'

const cb_max = 2560

fn cb_home(tag string) string {
	home := os.join_path(os.temp_dir(), 'cx_ncb_${tag}_${os.getpid()}')
	os.rmdir_all(home) or {}
	os.mkdir_all(home) or { panic(err) }
	os.write_file(os.join_path(home, 'p.cx'), cb_prog) or { panic(err) }
	return home
}

fn cb_run(home string, env string) {
	r := os.execute('env -u XDG_CACHE_HOME -u CX_NATIVE -u CX_NATIVE_KEEP -u CX_NATIVE_EMIT HOME=${os.quoted_path(home)} CX_NATIVE_CACHE_MAX=${cb_max} ${env} ${os.quoted_path(testenv.cx_bin())} --allow-read ${os.quoted_path(os.join_path(home,
		'p.cx'))} 2>&1')
	assert r.exit_code == 0, r.output
	assert r.output.contains('{one: 136016700}'), r.output
}

fn cb_root(home string) string {
	return os.join_path(home, '.cache', 'cx-native')
}

fn cb_files(home string) []string {
	root := cb_root(home)
	if !os.exists(root) {
		return []string{}
	}
	return os.walk_ext(root, '').map(it[root.len + 1..])
}

// cb_pid_named: <key>.<pid>.<ext…> or <key>.<ext>.<pid> — a temporary name
fn cb_pid_named(f string) bool {
	parts := os.file_name(f).split('.')
	return parts.len >= 3 && parts[0].len == 16
		&& parts[1..].any(it.len > 0 && it.bytes().all(it.is_digit()))
}

fn cb_plant(path string, age_s i64) {
	os.mkdir_all(os.dir(path)) or { panic(err) }
	os.write_file(path, 'x') or { panic(err) }
	t := int(time.now().unix() - age_s)
	os.utime(path, t, t) or { panic(err) }
}

// cb_until waits (at most 20 s) for OK
fn cb_until(ok fn () bool) bool {
	t0 := time.ticks()
	for time.ticks() - t0 < 20000 {
		if ok() {
			return true
		}
		time.sleep(50 * time.millisecond)
	}
	return ok()
}

fn cb_no_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no cc')
		return true
	}
	return false
}

fn test_a_build_that_ends_or_fails_leaves_no_temporary() {
	if cb_no_cc() {
		return
	}
	for tag, env in {
		'cc':     'CX_NATIVE_TCC=0'
		'tcc':    ''
		'failed': 'CX_NATIVE_TCC=0 CC=false'
	} {
		home := cb_home('a_${tag}')
		cb_run(home, env)
		ok := cb_until(fn [home] () bool {
			return !cb_files(home).any(cb_pid_named(it))
		})
		left := cb_files(home).filter(cb_pid_named(it))
		os.rmdir_all(home) or {}
		println('native_cache_bound a ${tag}: ${if ok { 'GREEN' } else { 'RED' }} left ${left}')
		assert ok, '${tag}: temporaries left: ${left}'
	}
}

fn test_a_sweep_removes_dead_temporaries_and_keeps_the_bound() {
	if cb_no_cc() {
		return
	}
	home := cb_home('b')
	defer {
		os.rmdir_all(home) or {}
	}
	root := cb_root(home)
	day := i64(86400)
	dead := ['00000000000000aa.4242.c', '00000000000000ab.4242.cc.c', '00000000000000ac.seed.4242',
		'00/00000000000000ad.4242.dylib', '00/00000000000000ae.pk.4242',
		'jobs/00000000000000af.4242.cc.job', 'packs/00000000000000b0.4242.tmp.dylib',
		'hb/00000000000000b1.4242']
	for f in dead {
		cb_plant(os.join_path(root, f), day)
	}
	fresh := ['00000000000000ba.4343.c', '00/00000000000000bb.4343.dylib']
	// sign.<i>.lock is shaped like a pid-named file, and an flock's file is
	// never written: its time is its creation's
	locks := ['locks/u1.lock', 'locks/u2.lock', 'locks/sign.0.lock']
	for f in locks {
		cb_plant(os.join_path(root, f), day)
	}
	// 3,000 shapes, 3,000 host-bound marks (hb/, one file a refused def: 32,444
	// of box-2's 52,514 files after four days) and 10 units in each of the 256
	// shards: 8,560 over a bound of 2,560; the older the index, the longer unused
	for i in 0 .. 3000 {
		cb_plant(os.join_path(root, '${i:016x}.seed'), 2 * day + i)
		cb_plant(os.join_path(root, 'hb', '${i:016x}'), 2 * day + i)
	}
	for s in 0 .. 256 {
		for i in 0 .. 10 {
			cb_plant(os.join_path(root, '${s:02x}', '${s:02x}${i:014x}.dylib'), 2 * day + i)
		}
	}
	// d — swept within the hour: the run leaves the cache as it is
	stamp := os.join_path(root, 'sweep.stamp')
	cb_plant(stamp, 60)
	for f in fresh {
		cb_plant(os.join_path(root, f), 5)
	}
	cb_run(home, 'CX_NATIVE_TCC=0')
	time.sleep(1500 * time.millisecond)
	n0 := cb_files(home).len
	println('native_cache_bound d: ${if n0 >= 8560 { 'GREEN' } else { 'RED' }} swept within the hour, ${n0} files stay')
	assert n0 >= 8560
	// b, c — the last sweep is two hours old: a new source to build sweeps
	cb_plant(stamp, 7200)
	for f in fresh {
		cb_plant(os.join_path(root, f), 5)
	}
	os.write_file(os.join_path(home, 'p.cx'), cb_prog.replace('[* \$i \$i]', '[* \$i \$i 1]')) or {
		panic(err)
	}
	cb_run(home, 'CX_NATIVE_TCC=0')
	ok := cb_until(fn [home, root, dead] () bool {
		return cb_files(home).len <= cb_max && !dead.any(os.exists(os.join_path(root, it)))
	})
	n := cb_files(home).len
	left := dead.filter(os.exists(os.join_path(root, it)))
	println('native_cache_bound b: ${if left.len == 0 { 'GREEN' } else { 'RED' }} dead temporaries left ${left}')
	println('native_cache_bound c: ${if n <= cb_max { 'GREEN' } else { 'RED' }} ${n} files of a bound of ${cb_max}')
	assert ok, '${n} files, dead temporaries ${left}'
	for f in fresh {
		assert os.exists(os.join_path(root, f)), 'a build in flight lost ${f}'
	}
	for f in locks {
		assert os.exists(os.join_path(root, f)), 'the sweep removed ${f}'
	}
	assert os.exists(os.join_path(root, '${0:016x}.seed')), 'the most recently used shape went'
	assert !os.exists(os.join_path(root, '${2999:016x}.seed')), 'the least recently used shape stayed'
	assert os.exists(os.join_path(root, 'hb', '${0:016x}')), 'the newest host-bound mark went'
	assert !os.exists(os.join_path(root, 'hb', '${2999:016x}')), 'the oldest host-bound mark stayed'
	assert os.exists(os.join_path(root, '7f', '7f${0:014x}.dylib')), 'the most recently used unit went'
	assert !os.exists(os.join_path(root, '7f', '7f${9:014x}.dylib')), 'the least recently used unit stayed'
}
