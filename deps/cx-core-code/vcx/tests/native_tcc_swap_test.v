module main

import os
import testenv

// native_tcc_swap_test.v — cx-private#2050, the bar's last clause: "a
// background re-compile with the optimizing compiler replaces the tcc code in
// a long-running process". The run-time tier builds a hot def's unit with
// tcc (tens of ms) and publishes it; the optimizing compiler (cc -O2) builds
// the same unit in the background while the program runs, and the running
// process loads that library and puts its function in the def's place — the
// calls after the swap run the optimized code, with the walker's answers.
// Before this, the background build only filled the cache for the NEXT
// process: a long run kept tcc's code (n-body cold 1,265 ms against 938 on
// box-1, cx-private#2050 issuecomment-7109943699).
//
// The program is deterministic without a timing bar: it runs its hot defs,
// then blocks on a line of stdin; the feeder releases that line only once
// the trace has named every tcc-built unit swapped (or after 120 s, which
// fails the test), so the calls after the line run after the swap.

const swap_program = '[?lib "cx-stdlib/env"]
[?lib "cx-stdlib/io"]
[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def pa (\$k \$m) [\$sum [?for [in \$i [\$range \$k \$k]] [yield [+ \$m \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i] [\$pa \$i 5]]]] [init 0]]]
{one: [\$go 200]}
[\$io:read-line [\$env:stdin]]
{two: [\$go 300]}'

fn swap_home(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_nswap_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn swap_in_tree() bool {
	// testenv.tcc_kit_dir: tcc.exe and lib/libtcc1.a, the build's rule
	// (cx-core-code#338)
	if testenv.tcc_kit_dir() == '' {
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

// swap_run runs the program with ENV; its stdin line comes from a feeder that
// waits (up to 120 s) until the trace names as many swapped units as tcc
// built, at least WANT of them; want 0 releases the line at once
fn swap_run(home string, env string, want int) string {
	cx := testenv.cx_bin()
	out := os.join_path(home, 'run.out')
	prog := os.join_path(home, 'swap.cx')
	os.write_file(prog, swap_program) or { panic(err) }
	feed := if want == 0 {
		'echo go'
	} else {
		'i=0; while [ $i -lt 1200 ]; do t=$(grep -c "^cx-native: tcc built " ${os.quoted_path(out)}); s=$(grep -c "^cx-native: swapped " ${os.quoted_path(out)}); if [ "$t" -ge ${want} ] && [ "$s" -ge "$t" ]; then break; fi; sleep 0.1; i=$((i+1)); done; echo go'
	}
	r := os.execute('( ${feed} ) | env HOME=${os.quoted_path(home)} ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)} > ${os.quoted_path(out)} 2>&1; echo "rc=$?" >> ${os.quoted_path(out)}')
	assert r.exit_code == 0, r.output
	return os.read_file(out) or { panic(err) }
}

fn swap_keys(lines []string, prefix string) []string {
	mut keys := []string{}
	for l in lines {
		if l.starts_with(prefix) {
			k := l.all_after(prefix).fields()[0]
			if k !in keys {
				keys << k
			}
		}
	}
	keys.sort()
	return keys
}

fn swap_answers(out string) []string {
	return out.split_into_lines().filter(!it.starts_with('cx-'))
}

fn test_the_optimizing_build_replaces_the_tcc_code_in_the_running_process() {
	if !swap_in_tree() {
		return
	}
	home := swap_home('on')
	defer {
		os.rmdir_all(home) or {}
	}
	walker := swap_run(home, 'CX_NATIVE=0', 0)
	assert walker.contains('{one: ') && walker.contains('{two: ') && walker.contains('rc=0'), walker
	out := swap_run(home, 'CX_NATIVE=sync CX_NATIVE_TRACE=1', 2)
	lines := out.split_into_lines()
	built := swap_keys(lines, 'cx-native: tcc built ')
	assert built.len >= 2, 'the hot defs were built by tcc: ${out}'
	swapped := swap_keys(lines, 'cx-native: swapped ')
	assert swapped == built, 'every tcc-built unit was replaced by its cc -O2 build in this process: built ${built}, swapped ${swapped}\n${out}'
	// the calls after the line ran the optimized code
	ranopt := swap_keys(lines, 'cx-native: ran optimized ')
	assert ranopt == built, 'the replaced functions answered calls in the same process: ${ranopt}\n${out}'
	assert !lines.any(it.contains('build failed') || it.contains('tcc failed')), out
	assert swap_answers(out) == swap_answers(walker), 'native ${out} vs walker ${walker}'
	dir := os.join_path(home, '.cache', 'cx-native')
	for k in built {
		assert os.exists(os.join_path(dir, k[..2], '${k}.dylib')) || os.exists(os.join_path(dir, k[..2], '${k}.so')), 'the optimized library is in the cache for later processes: ${os.ls(dir) or {
			[]
		}}'
	}
}

fn test_cx_native_tcc_0_has_nothing_to_swap() {
	if !swap_in_tree() {
		return
	}
	home := swap_home('off')
	defer {
		os.rmdir_all(home) or {}
	}
	walker := swap_run(home, 'CX_NATIVE=0', 0)
	out := swap_run(home, 'CX_NATIVE_TCC=0 CX_NATIVE=sync CX_NATIVE_TRACE=1', 0)
	lines := out.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: tcc built ') || it.starts_with('cx-native: swapped ')), out
	assert lines.any(it.starts_with('cx-native: ran ')), out
	assert swap_answers(out) == swap_answers(walker), 'native ${out} vs walker ${walker}'
}

fn test_a_failed_background_build_keeps_the_tcc_code_and_the_answers() {
	if !swap_in_tree() {
		return
	}
	home := swap_home('fail')
	defer {
		os.rmdir_all(home) or {}
	}
	// a compiler that fails: nothing is swapped, the tcc build answers on
	fake := os.join_path(home, 'failcc')
	os.write_file(fake, '#!/bin/sh\nexit 1\n') or { panic(err) }
	os.chmod(fake, 0o755) or { panic(err) }
	walker := swap_run(home, 'CX_NATIVE=0', 0)
	out := swap_run(home, 'CC=${os.quoted_path(fake)} CX_NATIVE=sync CX_NATIVE_TRACE=1', 0)
	lines := out.split_into_lines()
	assert swap_keys(lines, 'cx-native: tcc built ').len >= 2, out
	assert !lines.any(it.starts_with('cx-native: swapped ')), out
	assert swap_answers(out) == swap_answers(walker), 'native ${out} vs walker ${walker}'
}
