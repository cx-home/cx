module main

import os
import time
import testenv

// native_pack_images_test.v — https://github.com/cx-home/cx-core-code/issues/394
// The native tier loaded each unit's optimized build as a library of its own,
// and every image dyld maps pays at least one 16 KB page for each of its
// segments: a connector a-std walk that loaded 42 units held 42 more images
// than the walker (+2.6 MB resident: __TEXT +1.3, __LINKEDIT +0.65,
// __DATA_CONST +0.67). The pack links a load batch's units into one library
// (native_backend's pack section): a warm run of a program whose 40 defs each
// turn native maps ONE image for them, not 40. Read on box-2 12-08 before the
// pack: core main 648b76a3d, 40 distinct unit libraries in a warm run.

const npi_defs = 40

fn npi_program() string {
	mut s := []string{}
	for i in 1 .. npi_defs + 1 {
		// no [*]: tcc's in-memory build has no __builtin_mul_overflow
		s << '[?def f${i} (\$x) [+ [- \$x ${i}] [\$idiv \$x ${i + 1}]]]'
	}
	s << '[?let [= \$n 200000]'
	for i in 1 .. npi_defs + 1 {
		s << '  [= \$s${i} [\$sum [?for [in \$x [\$range 0 \$n]] [yield [\$f${i} \$x]]]]]'
	}
	s << '  [+ \$s1 \$s${npi_defs}]]'
	return s.join('\n') + '\n'
}

fn npi_run(cx string, dir string, env string) os.Result {
	cache := os.join_path(dir, 'cache')
	prog := os.join_path(dir, 'many.cx')
	return os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(cache)} CX_NATIVE_TRACE=1 ${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 2>&1')}")
}

// npi_images answers the distinct library images a traced run loaded units
// from: a pack's path, or a unit's own library under the cache
fn npi_images(out string) []string {
	mut imgs := []string{}
	for l in out.split_into_lines() {
		mut p := ''
		if l.starts_with('cx-native: pack ') {
			p = l.all_after('cx-native: pack ').all_before(' ')
		} else if l.starts_with('cx-native: /') && l.contains('/cx-native/')
			&& (l.ends_with('.dylib') || l.ends_with('.so')) {
			p = l.all_after('cx-native: ')
		}
		if p != '' && p !in imgs {
			imgs << p
		}
	}
	return imgs
}

fn npi_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

// npi_idle waits (at most 60 s) for the background shell's jobs: the unit
// builds and the pack a run's exit queued
fn npi_idle(dir string) {
	jobs := os.join_path(dir, 'cache', 'cx-native', 'jobs')
	for _ in 0 .. 600 {
		if (os.ls(jobs) or { []string{} }).filter(it.ends_with('.job')).len == 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	// the shell runs a job before it removes the job's file
	time.sleep(500 * time.millisecond)
}

fn test_a_warm_run_maps_one_image_for_its_40_units() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npi-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'many.cx'), npi_program()) or { panic(err) }
	walker := npi_run(cx, dir, 'CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	// The units are built first, by one CX_NATIVE=sync run: each def's unit
	// builds on its calling thread, so every unit's library (and its pack
	// source) is in the cache when the run ends, however loaded the box is
	// (https://github.com/cx-home/cx-private/issues/2177: in box-2's -j12
	// suite storm the default cold path built 2-3 units a run, and twelve
	// runs held 24 of the 40 — images a run 3 4 3 4 4 3 3 3 4 3 3 2 — where
	// alone it built ~10 a run). The pack is this test's subject, not the
	// background build's pace. A run that loaded its units from two or more
	// images queues their pack at its exit; the run after it loads the batch
	// from the pack. Three runs after the first at most; a box with no tcc
	// (a V tree with no thirdparty/tcc and no native-kit tcc: the first
	// run's trace names no .tcc build) builds the units' libraries with cc
	// in the warm-up already, and keeps the twelve-run bound it had.
	warm := npi_run(cx, dir, 'CX_NATIVE=sync')
	assert warm.exit_code == 0, warm.output
	assert npi_answer(warm.output) == npi_answer(walker.output), 'the sync answer differs from the walker: ${warm.output#[..2000]}'
	npi_idle(dir)
	mut counts := []int{}
	mut r := os.Result{}
	runs := if warm.output.contains('.tcc') { 4 } else { 12 }
	for i in 0 .. runs {
		r = npi_run(cx, dir, '')
		assert r.exit_code == 0, r.output
		assert npi_answer(r.output) == npi_answer(walker.output), 'the native answer differs from the walker: ${r.output#[..2000]}'
		counts << npi_images(r.output).len
		if i > 0 && counts.last() == 1 {
			break
		}
		npi_idle(dir)
	}
	ran := r.output.count('cx-native: ran ')
	imgs := npi_images(r.output)
	println('native_pack_images: ${npi_defs} defs; images a run after the sync warm-up: ${counts}; the last ran ${ran} native units')
	assert ran >= 10, 'a warm run ran ${ran} native units (want >= 10 of ${npi_defs}): ${r.output#[..2000]}'
	assert imgs.len == 1, 'a warm run loaded its units from ${imgs.len} images (want 1, the batch\'s pack; https://github.com/cx-home/cx-core-code/issues/394; a run after the sync warm-up: ${counts}): ${imgs#[..5]}'
	// a run that loads its batch from its one pack queues no other
	steady := npi_run(cx, dir, '')
	assert steady.exit_code == 0, steady.output
	assert npi_images(steady.output).len == 1, 'the next run loads from the one pack too: ${npi_images(steady.output)}'
	assert !steady.output.contains('cx-native: pack later'), 'a run that loaded from one pack queues no pack: ${steady.output#[..2000]}'
	// the switch's off arm loads each unit's own library again
	off := npi_run(cx, dir, 'CX_NATIVE_PACK=0')
	assert off.exit_code == 0, off.output
	assert npi_answer(off.output) == npi_answer(walker.output)
	assert npi_images(off.output).len >= 10, 'CX_NATIVE_PACK=0 loads the units\' own libraries: ${npi_images(off.output).len}'
	// a pack that no longer opens: its units load their own libraries and
	// drop the index that named it
	pack := imgs[0]
	os.rm(pack) or { panic(err) }
	gone := npi_run(cx, dir, '')
	assert gone.exit_code == 0, gone.output
	assert npi_answer(gone.output) == npi_answer(walker.output)
	assert !gone.output.contains('cx-native: pack '), 'no unit loads from a removed pack: ${gone.output#[..2000]}'
	assert npi_images(gone.output).len >= 10, 'the units load their own libraries: ${npi_images(gone.output).len}'
}
