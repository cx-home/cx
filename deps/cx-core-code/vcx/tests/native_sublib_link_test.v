module main

import os
import testenv

// native_sublib_link_test.v — cx-core-code#268 (the native executable's
// start-up at parity with the Go twin; cx-private#2008's native floor read
// 1.30x): `cx build --native` links OUT's libSystem imports against the
// /usr/lib/system libraries that implement them (libsystem_c,
// libsystem_kernel, libsystem_pthread, ...) and drops the ones OUT uses
// nothing from (-dead_strip_dylibs). Linked against libSystem.B.dylib alone,
// each import is bound at launch through libSystem's re-exports: the floor's
// 169 imports cost ~0.46 ms of dyld time before main (2.7 us an import; an
// empty C program importing the same symbols costs the same), the floor's
// start-up 2.54 ms against the Go twin's 2.08. Linked to the implementing
// libraries: 2.22 ms. The test builds the floor twice — as shipped, and with
// CX_NATIVE_SUBLIBS=0 (the A/B arm: libSystem only) — and reads the imports
// each image names: none from libSystem in the first, all of them in the
// second, and the first loads no library libSystem does not re-export.
// Mach-O only.

fn sublib_kit() bool {
	$if !macos {
		println('skip: the libSystem sub-library link is Mach-O only')
		return false
	}
	kit := os.getenv_opt('CX_NATIVE_KIT') or {
		os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	}
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// import_froms counts the images OUT's imports are bound to, by
// `dyld_info -imports`: '  0x0001  ___error  (from libsystem_kernel)'
fn import_froms(exe string) map[string]int {
	r := os.execute('dyld_info -imports ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'dyld_info -imports ${exe}: ${r.output}'
	mut froms := map[string]int{}
	for line in r.output.split_into_lines() {
		i := line.index('(from ') or { continue }
		from := line[i + 6..].trim_right(')').trim_space()
		froms[from]++
	}
	return froms
}

// load_dylibs answers the dylibs OUT's load commands name (`otool -L`)
fn load_dylibs(exe string) []string {
	r := os.execute('otool -L ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'otool -L ${exe}: ${r.output}'
	mut libs := []string{}
	for line in r.output.split_into_lines()[1..] {
		t := line.trim_space()
		if t.len > 0 {
			libs << t.all_before(' (')
		}
	}
	return libs
}

fn test_cx_build_native_binds_libsystem_imports_to_their_implementing_libraries() {
	if !sublib_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-sublib-link-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'h')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'floor.cx'), '[?def f () 0]\n') or { panic(err) }
	home := os.join_path(dir, 'h')
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native floor.cx -o floor')
	assert b.exit_code == 0, 'cx build --native: ${b.output}'
	bp :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} CX_NATIVE_SUBLIBS=0 ${os.quoted_path(cx)} build --native floor.cx -o floor_plain')
	assert bp.exit_code == 0, 'cx build --native (CX_NATIVE_SUBLIBS=0): ${bp.output}'
	for exe in ['floor', 'floor_plain'] {
		r :=
			os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${exe}')
		assert r.exit_code == 0, '${exe} runs: ${r.exit_code} ${r.output}'
	}
	froms := import_froms(os.join_path(dir, 'floor'))
	plain := import_froms(os.join_path(dir, 'floor_plain'))
	assert plain['libSystem'] > 0, 'the A/B arm binds its imports through libSystem: ${plain}'
	assert froms['libSystem'] == 0, 'OUT binds ${froms['libSystem']} imports through libSystem.B.dylib\'s re-exports (each one searched at launch, ~2.7 us; cx-core-code#268): every libSystem import names the library that implements it: ${froms}'
	assert froms['libsystem_c'] > 0 && froms['libsystem_kernel'] > 0, 'libc and the kernel calls from their own libraries: ${froms}'
	libs := load_dylibs(os.join_path(dir, 'floor'))
	// A sub-library OUT loads is one libSystem.B.dylib re-exports, which dyld
	// maps at launch whether OUT names it or not: the link adds no library to
	// the launch. ld keeps the load command of a library a reference resolved
	// against before -dead_strip removed it (libsystem_info, libunwind on
	// arm64 macOS 26), so one with no import costs nothing and is not a miss.
	reexports := libsystem_reexports()
	if reexports.len == 0 {
		println('skip: no SDK libSystem.B.tbd to read its re-exports from')
		return
	}
	mut sub := 0
	for lib in libs {
		if !lib.starts_with('/usr/lib/system/') {
			continue
		}
		sub++
		assert lib in reexports, 'OUT loads ${lib}, which libSystem.B.dylib does not re-export (a library the launch would not map otherwise): ${libs}'
	}
	assert sub > 0 && sub < reexports.len, 'OUT loads ${sub} of libSystem\'s ${reexports.len} re-exported libraries (-dead_strip_dylibs keeps the ones it resolved against): ${libs}'
}

// libsystem_reexports answers the /usr/lib/system libraries the SDK's
// libSystem.B.tbd re-exports (empty: no SDK)
fn libsystem_reexports() []string {
	r := os.execute('xcrun --show-sdk-path')
	if r.exit_code != 0 {
		return []string{}
	}
	tbd := os.read_file(os.join_path(r.output.trim_space(), 'usr', 'lib', 'libSystem.B.tbd')) or {
		return []string{}
	}
	mut libs := []string{}
	for part in tbd.split("'") {
		if part.starts_with('/usr/lib/system/') && part.ends_with('.dylib') && part !in libs {
			libs << part
		}
	}
	return libs
}
