module main

import os
import testenv

// native_par_worker_step_test.v — a native [par] loop's worker runs in an
// arena of its own, and a [?loop] in its share lets only a small run of its
// steps' garbage gather there before a [continue] gives it back
// (https://github.com/cx-home/cx-private/issues/2052, fannkuch-redux's peak:
// 12 workers, each with two pages of its arena written where one holds the
// work — 384 KB of the executable's 4,672 KB against the Go entry's 4,496).
// A loop gave its steps back once they had taken half a chunk (32,768 B), a
// measure set for one arena on one thread (n-body's main loop); every worker
// of a [par] loop bumped through that much of its own chunk, so the pages it
// wrote grew with the number of workers. Here eight workers each run a loop
// of 2,000 steps, a fresh 12-item array a step (about 112 B): the executable
// answers the walker's answer, and no worker's arena is bumped past 8,192 B
// (the trace's '[par] worker arena reached N B' line, one a worker).

const npw_program = "[?lib 'cx-stdlib/array' as=array]
[?def rp (\$p \$len)
  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def spin (\$b \$n)
  [?loop [= \$p [?for-array [in \$i [\$range 0 11]] [yield [+ \$i \$b]]]] [= \$i 0]
    [?if [= \$i \$n]
      [then [break [+ [* 100 [\$array:get \$p 1]] [\$array:get \$p 12]]]]
      [else [continue [\$rp \$p 5] [+ \$i 1]]]]]]
[?def main (\$n) [?let [= \$ts [?map [\$range 0 7] [using [?fn (\$b) [\$spin \$b \$n]]] [par]]] [?str \"{[\$sum \$ts]} {[\$max \$ts]}\"]]]
[\$main 2001]
"

fn npw_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn test_a_par_workers_loop_gives_its_steps_back_within_a_small_run() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npw-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'npw.cx')
	out := os.join_path(dir, 'npw')
	os.write_file(prog, npw_program) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, walker.output
	// 2,001 reversals of the first five items leave them reversed once
	assert walker.output.trim_space() == "'6116 1118'", walker.output
	if !npw_kit() {
		return
	}
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	assert !b.output.contains('fell back'), 'the build fell back: ${b.output}'
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)}")
	assert run.exit_code == 0, 'strict run: ${run.output}'
	assert !run.output.contains('fell back'), 'the strict run fell back: ${run.output}'
	lines := run.output.split_into_lines()
	got := lines.filter(!it.starts_with('cx-')).join('\n')
	assert got == walker.output.trim_space(), 'native ${got} vs walker ${walker.output.trim_space()}'
	assert lines.filter(it.starts_with('cx-native: native [par] loop, ')).len > 0, 'the [par] map ran as the serial native loop: ${run.output}'
	mut reached := []i64{}
	for l in lines {
		if l.starts_with('cx-native: [par] worker arena reached ') {
			reached << l.all_after('reached ').all_before(' ').i64()
		}
	}
	assert reached.len >= 2, 'no worker named how far its arena went: ${run.output}'
	over := reached.filter(it > 8192)
	assert over.len == 0, 'a worker\'s loop let its steps gather past 8,192 B of its arena: ${reached}'
}
