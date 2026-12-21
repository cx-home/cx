module store

import os

// cx-platform-store#169 (design-store162a 15:28, guard by design-store151d
// 18:28 ET 12-08): store main did not compile without -enable-globals —
// vcx/store/journal_run.v declared a __global under a bare `module store`, and
// `v test` passes the flag itself, so the suite hid it (make build-vcx rc 2 on
// a cx pin). The guard: every non-test .v file under this repository's vcx/
// that declares a __global opens with @[has_globals] before its module line.
fn test_every_file_with_a_global_opens_with_has_globals_169() {
	root := os.dir(os.dir(@FILE)) // vcx/
	files := os.walk_ext(root, '.v').filter(!it.ends_with('_test.v'))
	assert files.len > 100, 'the walk found ${files.len} .v files under ${root}'
	mut bad := []string{}
	mut with_globals := 0
	for f in files {
		text := os.read_file(f) or { continue }
		if !text.starts_with('__global') && !text.contains('\n__global') {
			continue
		}
		with_globals++
		// the lines before the module line (none when the file opens with it)
		head := if text.starts_with('module ') { '' } else { text.all_before('\nmodule ') }
		if !head.contains('@[has_globals]') {
			bad << f.all_after(root)
		}
	}
	assert with_globals > 0, 'no file under ${root} declares a __global (the guard reads nothing)'
	assert bad.len == 0, '${bad.len} file(s) declare a __global without @[has_globals] before their module line: ${bad}'
}
