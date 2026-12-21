module main

import os
import testenv

// native_fixup_opcodes_test.v — cx-core-code#268 (the native executable's
// start-up at parity with the Go twin; the graded floor read 1.056 on box-p,
// bar 1.02): `cx build --native` links OUT with the classic rebase/bind
// opcodes (-no_fixup_chains), not chained fixups. With chained fixups every
// launch of a native OUT took 6 (the floor) to 9 (binary-trees, fannkuch,
// spectral-norm) page-ins (ru_majflt) before main, against the Go twin's 0:
// a chained page's fixups are read from the page itself, so dyld pages in
// each __DATA_CONST / __DATA page that holds one before it rewrites it.
// Linked with the opcodes: 0 page-ins, the floor's start-up 2.33 -> 2.28 ms
// on box-2 arm64 (-2 %), binary-trees / spectral-norm / fannkuch -1 to -2 %,
// idle RSS the same or lower. The test builds the floor as shipped and with
// CX_NATIVE_FIXUP_CHAINS=1 (the A/B arm: chained fixups, as before), runs
// both, and reads each image's load commands: no LC_DYLD_CHAINED_FIXUPS in
// the first (its fixups are LC_DYLD_INFO_ONLY's opcodes), one in the second.
// Mach-O only.

fn fixup_kit() bool {
	$if !macos {
		println('skip: the fixup format is Mach-O only')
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

// load_commands counts the load commands of EXE by name (`otool -l`)
fn load_commands(exe string) map[string]int {
	r := os.execute('otool -l ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'otool -l ${exe}: ${r.output}'
	mut cmds := map[string]int{}
	for line in r.output.split_into_lines() {
		t := line.trim_space()
		if t.starts_with('cmd ') {
			cmds[t[4..].trim_space()]++
		}
	}
	return cmds
}

fn test_cx_build_native_links_out_with_fixup_opcodes_not_chained_fixups() {
	if !fixup_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-fixup-opcodes-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'h')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'floor.cx'), '[?def f () 0]\n') or { panic(err) }
	home := os.join_path(dir, 'h')
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native floor.cx -o floor')
	assert b.exit_code == 0, 'cx build --native: ${b.output}'
	bc :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} CX_NATIVE_FIXUP_CHAINS=1 ${os.quoted_path(cx)} build --native floor.cx -o floor_chained')
	assert bc.exit_code == 0, 'cx build --native (CX_NATIVE_FIXUP_CHAINS=1): ${bc.output}'
	for exe in ['floor', 'floor_chained'] {
		r :=
			os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${exe}')
		assert r.exit_code == 0, '${exe} runs: ${r.exit_code} ${r.output}'
		assert r.output.contains('status=ok'), '${exe} answers its program: ${r.output}'
	}
	chained := load_commands(os.join_path(dir, 'floor_chained'))
	assert chained['LC_DYLD_CHAINED_FIXUPS'] == 1, 'the A/B arm links with chained fixups, as before: ${chained}'
	cmds := load_commands(os.join_path(dir, 'floor'))
	assert cmds['LC_DYLD_CHAINED_FIXUPS'] == 0, 'OUT is linked with chained fixups: dyld pages in every __DATA page that holds one at each launch (6-9 page-ins before main; the Go twin 0; cx-core-code#268) — link it with the rebase/bind opcodes (-no_fixup_chains): ${cmds}'
	assert cmds['LC_DYLD_INFO_ONLY'] == 1, 'OUT\'s fixups are LC_DYLD_INFO_ONLY\'s rebase/bind opcodes: ${cmds}'
}
