module main

import os
import time
import testenv

// native_tcc_memory_test.v — cx-private#2088, the wall clause: "the gate's
// wall time for the native set is within 1.1x of the same set with the tier
// off (CX_NATIVE_TCC=0)". The tier's first build was tcc.exe writing
// <key>.tcc.dylib, signing it (`codesign -f -s -`) and cx loading it, and
// the first dlopen of every new library waits for syspolicyd's assessment:
// 160-660 ms a unit on box-2 (11-27) against 20-50 ms of compile — the
// native selection loaded ~950 of them, then each unit's optimizing build's
// library again, and ran 1.27x the tier-off arm. With libtcc in cx the
// first build is in memory: no library file, no signature, no dlopen.
//
// Eight processes under eight HOMEs (the gate's shape: a HOME a test) run a
// hot def each at once; a `codesign` first on PATH records every call. The
// bar here: every unit is built by tcc in memory (the trace's 'tcc built
// <key> in memory'), no codesign call and no '.tcc.' file comes of the
// tier's first build, and every process answers as the walker.

const mem_procs = 8

fn mem_program(k int) string {
	return '[?def f (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i ${k}]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$f \$i]]]] [init 0]]]
[\$go 200]'
}

fn mem_answer(k int) i64 {
	mut s := i64(0)
	for i in 1 .. 201 {
		s += i64(i) * i64(i + 1) / 2
	}
	return s * i64(k)
}

const mem_codesign = '#!/bin/sh
echo "\$*" >> "\$CX_SIGN_PROBE/calls"
exec /usr/bin/codesign "\$@"
'

fn mem_in_tree() bool {
	// CX_NATIVE_TCC=0 turns the tier off (the merge gate's env until
	// cx-private#2088 closes): there is no tcc build to grade
	if os.getenv('CX_NATIVE_TCC') == '0' {
		println('skip: CX_NATIVE_TCC=0 turns the tcc tier off')
		return false
	}
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	if !os.exists(os.join_path(d, 'tcc.exe')) || !os.exists(os.join_path(d, 'lib', 'libtcc1.a'))
		|| !os.exists(os.join_path(d, 'lib', 'libtcc.a')) {
		println('skip: no tcc with libtcc beside the pinned v (${d})')
		return false
	}
	return true
}

fn test_8_homes_build_their_hot_defs_in_memory_with_no_signature_and_no_library() {
	if !mem_in_tree() {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_ntmem_${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	fbin := os.join_path(root, 'bin')
	probe := os.join_path(root, 'probe')
	os.mkdir_all(fbin) or { panic(err) }
	os.mkdir_all(probe) or { panic(err) }
	os.write_file(os.join_path(fbin, 'codesign'), mem_codesign) or { panic(err) }
	os.chmod(os.join_path(fbin, 'codesign'), 0o755) or { panic(err) }
	cx := testenv.cx_bin()
	mut sh := []string{}
	for i in 0 .. mem_procs {
		home := os.join_path(root, 'h${i}')
		os.mkdir_all(home) or { panic(err) }
		prog := os.join_path(root, 'p${i}.cx')
		os.write_file(prog, mem_program(3000 + i)) or { panic(err) }
		sh << 'HOME=${os.quoted_path(home)} PATH=${os.quoted_path(fbin)}:"\$PATH" CX_SIGN_PROBE=${os.quoted_path(probe)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e "\$(cat ${os.quoted_path(prog)})" > ${os.quoted_path(os.join_path(root,
			'o${i}'))} 2>&1 &'
	}
	script := os.join_path(root, 'run.sh')
	os.write_file(script, sh.join('\n') + '\nwait\n') or { panic(err) }
	t0 := time.now()
	r := os.execute('/bin/sh ${os.quoted_path(script)}')
	assert r.exit_code == 0, r.output
	mut built := 0
	for i in 0 .. mem_procs {
		o := os.read_file(os.join_path(root, 'o${i}')) or { panic(err) }
		lines := o.split_into_lines()
		assert lines.filter(!it.starts_with('cx-')).join('\n') == mem_answer(3000 + i).str(), 'process ${i} answered ${o}'
		assert lines.any(it.starts_with('cx-native: ran ')), 'process ${i} ran native: ${o}'
		tl := lines.filter(it.starts_with('cx-native: tcc built '))
		assert tl.len > 0 && tl.all(it.contains(' in memory ')), 'process ${i} built its unit with tcc in memory: ${o}'
		ll := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
		assert ll.len == tl.len && ll.all(it.ends_with('.tcc in memory')), 'process ${i} loaded each unit from memory: ${ll}'
		assert !lines.any(it.contains('tcc failed') || it.contains('does not load')), 'process ${i}: ${o}'
		built += tl.len
		names := os.walk_ext(os.join_path(root, 'h${i}', '.cache', 'cx-native'), '').map(os.file_name(it))
		assert !names.any(it.contains('.tcc.')), 'no tcc library file in process ${i}\'s cache: ${names}'
	}
	calls := (os.read_file(os.join_path(probe, 'calls')) or { '' }).split_into_lines()
	println('native_tcc_memory: ${mem_procs} processes in ${mem_procs} HOMEs, ${built} tcc builds in memory, ${calls.len} codesign calls, ${time.since(t0).milliseconds()} ms')
	assert built >= mem_procs, 'every process built its unit: ${built}'
	assert calls.len == 0, 'the tier\'s first build signs nothing: ${calls}'
}
