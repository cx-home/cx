module main

import os
import testenv

// native_given_release_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: peak 1.58 of
// Go's, bar 1.05). A native fold releases its round's arena at each round's end (native_arena_release), and with
// it the given nodes whose native copies lay in what it gives back (native_given_release, cx-private#1934). A
// program that handed native code any given node — a module's text constant is one — paid three arrays on the
// collector's heap at every release that gave anything back: the released ranges' two bounds and the list of
// nodes to forget, the last empty nearly always. Nothing else in a line-writing fold allocates there, so the
// collector never ran and its heap only grew: fasta's built program at 25,000,000 held 3.89 MB of its own
// written pages against 3.03 MB at 1,000 letters (Go: 2.94 at both); a fold writing 4,000,000 lines peaked
// 6,592 KB resident against 5,792 at 20,000 (box-2 arm64, x2 equal).
//
// Now the release reads the ranges from the arena's chunks as it goes and keeps the nodes to forget in a
// buffer on its own stack: no allocation. The bars: the built program writes the same lines at both sizes'
// start (the answer is the walker's, CX_NATIVE=0), and its peak at 4,000,000 lines is at most 256 KB over its
// peak at 20,000.

const given_release_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?lib \x27cx-stdlib/io\x27 as=io]
[?lib \x27cx-stdlib/env\x27 as=env]
[?const text \x27abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\x27]
[?def lines impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io:write-string \$out [\$concat [\$str:slice \$text 1 [+ 1 [% \$i 60]]] "\\n"]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$lines [\$nth [\$env:argv] 3] [\$str:to-int [\$nth [\$env:argv] 2]]] [\$env:exit 0]]
'

fn given_release_peak_kb(cmd string, runs int) i64 {
	mut least := i64(0)
	for _ in 0 .. runs {
		t := os.execute('/usr/bin/time -l ${cmd} 2>&1')
		assert t.exit_code == 0, t.output
		mut kb := i64(0)
		for line in t.output.split_into_lines() {
			l := line.trim_space()
			if l.contains('maximum resident set size') {
				kb = l.all_before(' ').i64() / 1024
			}
		}
		assert kb > 0, 'no peak resident set in ${t.output}'
		if least == 0 || kb < least {
			least = kb
		}
	}
	return least
}

fn test_a_native_fold_s_release_allocates_nothing_on_the_collector_s_heap() {
	$if !macos {
		println('skip: reads the peak with /usr/bin/time -l')
		return
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_ngr_${os.getpid()}')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'lines.cx')
	os.write_file(prog, given_release_program) or { panic(err) }
	out := os.join_path(dir, 'lines')
	b :=
		os.execute('HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 2000 /dev/null 2>&1')
	assert b.exit_code == 0, 'cx build --native --native-only failed: ${b.output}'
	// the same lines as the walker's
	wf := os.join_path(dir, 'walker.txt')
	nf := os.join_path(dir, 'native.txt')
	w :=
		os.execute('HOME=${os.quoted_path(home)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 5000 ${os.quoted_path(wf)}')
	assert w.exit_code == 0, w.output
	n :=
		os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)} 5000 ${os.quoted_path(nf)}')
	assert n.exit_code == 0, n.output
	wt := os.read_file(wf) or { panic(err) }
	nt := os.read_file(nf) or { panic(err) }
	assert wt.count('\n') == 5000 && wt == nt, 'the built program wrote ${nt.len} bytes where the walker (CX_NATIVE=0) wrote ${wt.len}'
	small :=
		given_release_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)} 20000 /dev/null', 2)
	large :=
		given_release_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)} 4000000 /dev/null', 2)
	page := os.page_size()
	bound := i64(256) * i64(page) / 16384
	assert large <= small + bound, 'a native fold that writes 4,000,000 lines peaks at ${large} KB resident against ${small} at 20,000 lines: each round\'s release allocated on the collector\'s heap (the released ranges and the list of given nodes to forget), which no collection ran to reclaim; the release allocates nothing, so the two peaks lie within ${bound} KB (https://github.com/cx-home/cx-private/issues/2052)'
}
