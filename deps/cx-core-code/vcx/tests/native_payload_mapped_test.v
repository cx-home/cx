module main

import os
import testenv

// native_payload_mapped_test.v — cx-core-code#268 (the native executable's
// start-up at parity with the Go twin): a `cx build` executable reads its
// payload from its own image as dyld mapped it — the payload sits inside
// __LINKEDIT, just before the code signature (build_verb.v
// macho_grow_linkedit) — not by opening its own file again: no realpath of
// argv[0], no open, stat, three reads and a mapping before the first line
// runs. The file is never read, so an executable whose mode lets it run but
// not be read (chmod 111) still runs its program; reading its own file, it
// lost its payload and ran as a bare cx ('program source must be non-empty').
// The executable is found by its own header, not as dyld's image 0, so a
// library inserted ahead of it (DYLD_INSERT_LIBRARIES) changes nothing.
// Mach-O only.

fn payload_kit() bool {
	$if !macos {
		println('skip: the mapped-image payload read is Mach-O only')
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

fn test_cx_build_executable_runs_its_payload_without_reading_its_own_file() {
	if !payload_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-payload-mapped-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'h')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), "[?lib 'cx-stdlib/strings' as=s]\n[\$s:upper 'mapped']\n") or {
		panic(err)
	}
	home := os.join_path(dir, 'h')
	for native in [false, true] {
		out := if native { 'p_native' } else { 'p_interp' }
		flag := if native { ' --native' } else { '' }
		b :=
			os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build${flag} p.cx -o ${out}')
		assert b.exit_code == 0, 'cx build${flag}: ${b.output}'
		exe := os.join_path(dir, out)
		r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${out}')
		assert r.exit_code == 0 && r.output.contains('MAPPED'), '${out} runs its program: ${r.exit_code} ${r.output}'
		os.chmod(exe, 0o111) or { panic(err) }
		x := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${out}')
		assert x.exit_code == 0 && x.output.contains('MAPPED'), '${out} at mode 111 (runs, cannot be read) runs its program from its mapped image, not its file: ${x.exit_code} ${x.output}'
		v := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${out} --version')
		assert v.exit_code == 0 && v.output.contains('program'), '${out} --version at mode 111 names its program: ${v.output}'
		os.chmod(exe, 0o755) or {}
		// a library inserted ahead of the executable (DYLD_INSERT_LIBRARIES)
		// can be dyld's image 0: the payload is the main executable's, read
		// from its own header, so the program still runs
		ins := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} DYLD_INSERT_LIBRARIES=/usr/lib/libz.1.dylib ./${out} < /dev/null')
		assert ins.exit_code == 0 && ins.output.contains('MAPPED'), '${out} with a library inserted ahead of it runs its program: ${ins.exit_code} ${ins.output}'
	}
}
