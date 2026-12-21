module main

import os

// embed_scan_arg_limit_test.v — https://github.com/cx-home/cx-private/issues/2144 item 6, fixture first.
//
// vcx/Makefile's EMBED_SRC (every file a V source of this build names in a
// `$embed_file('…')`) was read by ONE `$(shell grep … $(EMBED_SCAN_V) …)`, the
// whole word list of scanned .v files inside the command. make runs that as
// `$(SHELL) -c '<command>'`, and Linux refuses any single argument over 128 KiB
// (MAX_ARG_STRLEN). A front door's list is ~206 KB on a macOS box and ~144 KB
// under the release container's /build, so every vcx sub-make in the linux
// release build printed `/bin/bash: Argument list too long`, EMBED_SRC read
// EMPTY there, and the embedded sources fell out of the linux build's input
// hash (a byte changed in one of them did not change the build id).
//
// macOS has no per-argument limit, so the test brings one: a SHELL that refuses
// any `-c` string over 8 KiB (this checkout's own scan list is ~19 KB, a front
// door's far more). The answer must not depend on it — EMBED_SRC under the cap
// equals EMBED_SRC without it, and names at least one file. This lane BUILDS
// NOTHING: `print-%` is a member of CX_V_FREE_GOALS / NONBUILD_GOALS.

const arg_cap = 8192

fn repo_root() string {
	return os.dir(@VMODROOT)
}

fn make_print(var string, shell string) string {
	vcx_dir := os.join_path(repo_root(), 'vcx')
	sh := if shell == '' { '' } else { 'SHELL=${shell} ' }
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} ${sh}print-${var} 2>/dev/null')
	assert r.exit_code == 0, 'make print-${var} must exit 0 (builds nothing): ${r.output}'
	lines := r.output.trim_space().split_into_lines()
	return if lines.len == 0 { '' } else { lines.last().trim_space() }
}

// capped_shell writes a bash that refuses a `-c` command over arg_cap bytes the
// way Linux's execve refuses an argument over MAX_ARG_STRLEN.
fn capped_shell() string {
	dir := os.join_path(os.temp_dir(), 'embed_scan_cap_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'capsh')
	os.write_file(path, '#!/bin/bash\nif [ "\$1" = "-c" ] && [ \${#2} -gt ${arg_cap} ]; then echo "\$0: Argument list too long" >&2; exit 126; fi\nexec /bin/bash "\$@"\n') or {
		panic(err)
	}
	os.chmod(path, 0o755) or { panic(err) }
	return path
}

fn test_embed_src_does_not_depend_on_the_argument_limit() {
	plain := make_print('EMBED_SRC', '')
	assert plain.fields().len > 0, 'EMBED_SRC must name the embedded sources of this checkout (got none)'
	scan := make_print('EMBED_SCAN_V', '')
	assert scan.len > arg_cap, 'the fixture needs a scan list longer than the ${arg_cap}-byte cap (${scan.len} bytes)'
	capped := make_print('EMBED_SRC', capped_shell())
	assert capped == plain, 'EMBED_SRC under a ${arg_cap}-byte argument cap must equal it without one: ${capped.fields().len} of ${plain.fields().len} files (the scan list went into one shell argument)'
}
