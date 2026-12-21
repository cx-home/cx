module main

import os
import testenv

// corpus_interpreter_tag_native_test.v — cx-core-code#341 S6: a corpus case tagged
// `interpreter` states a property of this interpreter (prof-049: the float step's inline
// field read against the int step's walk, a ratio <= 0.75), yet nothing kept the native
// tier off its defs: on a warm cache, or under CX_NATIVE=sync, both steps ran as native
// code and the case read 2.5. The program run (corpus/grade.v) now reads the tier as off
// for such a case, as CX_NATIVE=0 does. A file of three cases over one def — tagged,
// untagged, tagged — run under CX_NATIVE=sync with CX_NATIVE_TRACE, each case's trace
// lines read up to its CX_FIXTURE_TIMING line: the untagged case runs the def's native
// unit, the tagged cases run none — not the first, before any unit exists, and not the
// third, after the second case built and ran one.

const citn_def = '[?def tw (\$a \$b) [?loop [= \$k 0] [= \$s 0] [?if [= \$k \$a] [then [break \$s]] [else [continue [+ \$k 1] [+ \$s \$b]]]]]]'

const citn_call = '[+ [\$tw 10 2] [\$tw 20 3] [\$tw 30 4] [\$tw 40 5] [\$tw 50 6] [\$tw 60 7]]'

fn citn_case(id string, tags string) string {
	return ' [case id=${id} level=core\n  [tags ${tags}]\n  [title "${id}"]\n  [in-cx [#\n[empty]\n#]]\n  [in-code [#\n${citn_def}\n${citn_call}\n#]]\n  [out-text [#\n1120\n#]]\n ]\n'
}

fn test_a_case_tagged_interpreter_runs_no_native_unit() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, so no native unit to keep out')
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'citn-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'cache')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	f := os.join_path(dir, 'itag.cxd')
	os.write_file(f, '[test-suite name=itag ring=1\n' + citn_case('itag-1-tagged', 'interpreter') +
		citn_case('itag-2-untagged', 'plain') + citn_case('itag-3-tagged', 'interpreter') + ']\n') or {
		panic(err)
	}
	r := os.execute('cd ${os.quoted_path(dir)} && env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'cache'))} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_FIXTURE_TIMING=1 ${os.quoted_path(cx)} corpus --manual-clock itag.cxd 2>&1')
	assert r.exit_code == 0, 'the three cases did not all pass:\n${r.output}'
	mut seg := map[string][]string{}
	mut cur := []string{}
	for l in r.output.split_into_lines() {
		if l.starts_with('[fixtures] case itag.cxd/') {
			seg[l.all_after('itag.cxd/').all_before(' ')] = cur
			cur = []string{}
		} else if l.starts_with('cx-native:') {
			cur << l
		}
	}
	assert seg.len == 3, 'no per-case timing line for each case:\n${r.output}'
	assert seg['itag-2-untagged'].any(it.starts_with('cx-native: ran ')), 'the untagged case ran no native unit, so the test reads nothing:\n${r.output}'
	for id in ['itag-1-tagged', 'itag-3-tagged'] {
		assert !seg[id].any(it.starts_with('cx-native: ran ')), 'a case tagged interpreter ran a native unit (${id}):\n${r.output}'
		assert !seg[id].any(it.starts_with('cx-native: note ')), 'a case tagged interpreter noted an answer for the native compiler (${id}):\n${r.output}'
	}
}
