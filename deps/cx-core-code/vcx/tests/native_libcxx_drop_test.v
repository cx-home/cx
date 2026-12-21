module main

import os
import testenv

// native_libcxx_drop_test.v — cx-core-code#268 (the native executable's
// start-up at parity with the Go twin; the graded floor read 1.056 on box-p,
// bar 1.02): an OUT that calls nothing in libc++ does not load it. The kit's
// re2 objects are loaded from their archive by a reference the cli's regex
// code makes, so ld resolved their C++ calls against libc++ and kept its load
// command although -dead_strip removed every one of them: the floor loaded
// libc++ and ran its initializers at each launch with no import from it
// (box-2 arm64: 2.048 -> 2.022 ms without it). The test builds the floor as
// shipped and with CX_NATIVE_LIBCXX=1 (the A/B arm: linked as before) and a
// program that compiles a regex (cx-stdlib/re is RE2: its calls do import
// from libc++), runs the three, and reads each image's load commands: no
// libc++ in the floor, libc++ in the A/B arm and in the regex program, whose
// answer is RE2's. Mach-O only.

fn libcxx_kit() bool {
	$if !macos {
		println('skip: the libc++ load command is Mach-O only')
		return false
	}
	kit := os.getenv_opt('CX_NATIVE_KIT') or {
		os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	}
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	largs := os.read_lines(os.join_path(kit, 'link.args')) or { []string{} }
	if '-lc++' !in largs {
		println('skip: the kit links no libc++ (no re2 in it)')
		return false
	}
	return true
}

// loads_libcxx answers whether EXE's load commands name libc++ (`otool -L`)
fn loads_libcxx(exe string) bool {
	r := os.execute('otool -L ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'otool -L ${exe}: ${r.output}'
	return r.output.contains('/libc++')
}

fn test_cx_build_native_out_loads_libcxx_only_when_it_imports_from_it() {
	if !libcxx_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-libcxx-drop-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'h')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'floor.cx'), '[?def f () 0]\n') or { panic(err) }
	os.write_file(os.join_path(dir, 're.cx'), "[?lib 'cx-stdlib/re' as=re]\n[\$re:replace [\$re:compile \"b+\"] \"abbbc\" \"-\"]\n") or {
		panic(err)
	}
	home := os.join_path(dir, 'h')
	env := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)}'
	for b in [
		'${os.quoted_path(cx)} build --native floor.cx -o floor',
		'CX_NATIVE_LIBCXX=1 ${os.quoted_path(cx)} build --native floor.cx -o floor_cxx',
		'${os.quoted_path(cx)} build --native --allow-all re.cx -o re',
	] {
		r := os.execute('${env} ${b}')
		assert r.exit_code == 0, '${b}: ${r.output}'
	}
	for exe in ['floor', 'floor_cxx'] {
		r := os.execute('${env} ./${exe}')
		assert r.exit_code == 0, '${exe} runs: ${r.exit_code} ${r.output}'
		assert r.output.contains('status=ok'), '${exe} answers its program: ${r.output}'
	}
	rr := os.execute('${env} ./re')
	assert rr.exit_code == 0, 're runs: ${rr.exit_code} ${rr.output}'
	assert rr.output.contains('a-c'), 'the regex program answers RE2\'s replace: ${rr.output}'
	assert loads_libcxx(os.join_path(dir, 'floor_cxx')), 'the A/B arm loads libc++, as before'
	assert loads_libcxx(os.join_path(dir, 're')), 'a program that calls RE2 keeps libc++ (its imports are from it)'
	assert !loads_libcxx(os.join_path(dir, 'floor')), 'the floor loads libc++ and imports nothing from it: dyld maps it and runs its initializers at each launch (cx-core-code#268) — relink without -lc++ when OUT imports nothing from it'
}
