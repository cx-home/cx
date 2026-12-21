module main

import os
import testenv

// reduce_fresh_source_collect_test.v — https://github.com/cx-home/cx-core-code/issues/434 :
// a compiled [?reduce] whose source is a fresh sequence (built in the call, bound to
// no name) answered over another sequence when a collection ran while its [init …]
// kid was evaluated. The program (testdata/reduce_fresh_source/c14.cx, the c14 def of
// the CXER registry report over this repository's own tree) folds the vcx/*.v texts,
// with init = the stdlib/*.cx texts + the conformance/*.cxd texts; the right answer
// is the sum of the three file counts on every one of its 8 calls. On the release
// head 10f6972dc (V e7fdf072a5) 8 of 16 processes answered 139 or 202 on call 1
// (1,196 right), 0 of 16 with the collector deferred (VGC_NEXT_GC_MB=6000); the fix
// (cx-home/v b9329df2b3, https://github.com/cx-home/v/issues/129) reads 0 of 16.
// The loss is on the release build only (cx-dev read 0 of 8), and on a process's
// first call with a cold cache: each process gets a cache directory of its own.
const processes = 16

fn count_files(dir string, pattern string, exclude string) int {
	mut cmd := 'find ${os.quoted_path(dir)} -name ${os.quoted_path(pattern)}'
	if exclude != '' {
		cmd += ' -not -path ${os.quoted_path(exclude)}'
	}
	res := os.execute(cmd)
	assert res.exit_code == 0, 'find failed: ${res.output}'
	return res.output.split_into_lines().filter(it.trim_space() != '').len
}

fn test_a_fresh_reduce_source_survives_a_collection_in_its_init() {
	// the release build (vcx/target/cx): the dev build's walker frames do not lose it
	cx := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.is_file(cx) {
		testenv.skip_lane('missing prerequisite: vcx/target/cx (make build-vcx) — the loss reads on the release build')
		return
	}
	root := os.dir(@VMODROOT)
	v := os.join_path(root, 'vcx')
	want := count_files(v, '*.v', os.join_path(v, 'target', '*')) +
		count_files(os.join_path(root, 'stdlib'), '*.cx', '') +
		count_files(os.join_path(root, 'conformance'), '*.cxd', '')
	assert want > 0
	src := os.read_file(os.join_path(@VMODROOT, 'tests', 'testdata', 'reduce_fresh_source',
		'c14.cx')) or { panic(err) }
	dir := os.join_path(os.temp_dir(), 'cx_reduce_fresh_source_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'c14.cx')
	os.write_file(prog, src.replace('@ROOT@', root)) or { panic(err) }
	right := '${want}'
	mut wrong := []string{}
	for i in 1 .. processes + 1 {
		cache := os.join_path(dir, 'cache${i}')
		res := os.execute('env -u MallocNanoZone XDG_CACHE_HOME=${os.quoted_path(cache)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert res.exit_code == 0, 'process ${i} failed: ${res.output}'
		lines := res.output.split_into_lines().filter(it.len > 0 && it[0].is_digit())
		assert lines.len == 1, 'process ${i} printed no answer line: ${res.output}'
		answers := lines[0].fields()
		assert answers.len == 8, 'process ${i}: ${lines[0]}'
		if answers.any(it != right) {
			wrong << 'process ${i}: ${lines[0]}'
		}
	}
	assert wrong.len == 0, '${wrong.len} of ${processes} processes answered over another sequence (want ${want} on every call; cx ${cx}):\n${wrong.join('\n')}'
}
