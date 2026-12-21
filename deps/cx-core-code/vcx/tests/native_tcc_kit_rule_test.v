module main

import os

// native_tcc_kit_rule_test.v — https://github.com/cx-home/cx-private/issues/2050
// (the run-time native tier): the Makefile takes V's tcc into cx and its kit
// only when the directory holds BOTH tcc.exe and lib/libtcc1.a — the pair the
// run-time looks for (native_tcc_dir). A V tree whose thirdparty/tcc has
// tcc.exe but no libtcc1.a (box-d3's x86 V: lib/ holds libc.dylib +
// libgc.a) failed `make cli-kit` on core main 15dafbf7 with
// 'cp: …/libtcc1.a: No such file or directory'; such a tree builds with cc as
// before. Read through vcx/Makefile's print-% goal: builds nothing.
//
// https://github.com/cx-home/cx-core-code/issues/318: a kit is the HOST's only
// when its tcc.exe runs here and names the host's arch and OS ('tcc version …
// (AArch64 Darwin)'). box-1's Linux build in a container over a macOS V tree
// took the Mach-O kit, set -d cx_libtcc, and failed to link (undefined
// reference to tcc_delete): a kit of another OS or arch, or one whose tcc.exe
// does not run, counts as no kit — no cx_tcc_dir, no cx_libtcc, cc as before.

fn repo_root() string {
	return os.dir(@VMODROOT)
}

fn make_var_for(name string, dir string) string {
	vcx_dir := os.join_path(repo_root(), 'vcx')
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} print-${name} CX_TCC_DIR=${dir} 2>/dev/null')
	assert r.exit_code == 0, 'make print-${name} must exit 0 (builds nothing): ${r.output}'
	return r.output.trim_space()
}

fn tcc_kit_for(dir string) string {
	return make_var_for('CX_TCC_KIT', dir)
}

// host_target: the '(<arch> <os>)' a tcc built for this host prints in -v.
fn host_target() string {
	u := os.uname()
	arch := match u.machine {
		'arm64', 'aarch64' { 'AArch64' }
		else { u.machine }
	}
	return '(${arch} ${u.sysname})'
}

// fake_tcc: a kit directory whose tcc.exe prints 'tcc version … <target>' for
// -v (target '' = an empty, non-running tcc.exe), with libtcc1.a when
// with_lib and libtcc.a + include/libtcc.h when with_libtcc.
fn fake_tcc_kit(name string, target string, with_lib bool, with_libtcc bool) string {
	d := os.join_path(os.temp_dir(), 'cx-tcc-kit-rule-${os.getpid()}-${name}')
	os.mkdir_all(os.join_path(d, 'lib', 'include')) or { panic(err) }
	os.mkdir_all(os.join_path(d, 'include')) or { panic(err) }
	exe := os.join_path(d, 'tcc.exe')
	if target == '' {
		os.write_file(exe, '') or { panic(err) }
	} else {
		os.write_file(exe, '#!/bin/sh\necho \'tcc version 0.9.28rc 2026-01-10 HEAD@5ec0e6f8 ${target}\'\n') or {
			panic(err)
		}
		os.chmod(exe, 0o755) or { panic(err) }
	}
	if with_lib {
		os.write_file(os.join_path(d, 'lib', 'libtcc1.a'), '') or { panic(err) }
	}
	if with_libtcc {
		os.write_file(os.join_path(d, 'lib', 'libtcc.a'), '') or { panic(err) }
		os.write_file(os.join_path(d, 'include', 'libtcc.h'), '') or { panic(err) }
	}
	return d
}

fn fake_tcc(name string, with_lib bool) string {
	return fake_tcc_kit(name, host_target(), with_lib, false)
}

fn other_os() string {
	return if os.uname().sysname == 'Linux' { 'Darwin' } else { 'Linux' }
}

fn other_arch() string {
	return if host_target().starts_with('(AArch64') { 'x86_64' } else { 'AArch64' }
}

fn test_a_tcc_with_its_runtime_library_goes_into_the_kit() {
	d := fake_tcc('both', true)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == d
}

fn test_a_tcc_without_libtcc1_stays_out_and_the_kit_builds_with_cc() {
	d := fake_tcc('nolib', false)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == ''
}

fn test_the_kit_and_the_baked_dir_read_the_same_guard() {
	src := os.read_file(os.join_path(repo_root(), 'vcx', 'Makefile')) or { panic(err) }
	for l in src.split_into_lines() {
		if l.contains('cx_tcc_dir=') || l.contains('libtcc1.a \$(CLI_KIT)') {
			assert l.contains('CX_TCC_KIT'), 'every tcc consumer reads CX_TCC_KIT: ${l}'
		}
	}
}

fn test_the_hosts_kit_with_libtcc_links_libtcc() {
	d := fake_tcc_kit('host-libtcc', host_target(), true, true)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == d
	assert make_var_for('CX_LIBTCC_DEFINE', d) == '-d cx_libtcc'
}

// cx-core-code#318: box-1's ubuntu container over a macOS V tree.
fn test_a_kit_of_another_os_is_no_kit() {
	d := fake_tcc_kit('other-os', '(${host_target().all_after('(').all_before(' ')} ${other_os()})',
		true, true)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == '', 'a tcc kit of another OS is not baked in'
	assert make_var_for('CX_LIBTCC_DEFINE', d) == '', 'no -d cx_libtcc for a kit of another OS'
}

fn test_a_kit_of_another_arch_is_no_kit() {
	d := fake_tcc_kit('other-arch', '(${other_arch()} ${os.uname().sysname})', true, true)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == '', 'a tcc kit of another arch is not baked in'
	assert make_var_for('CX_LIBTCC_DEFINE', d) == ''
}

// The Linux face of #318: the Mach-O tcc.exe does not run in the container.
fn test_a_kit_whose_tcc_does_not_run_is_no_kit() {
	d := fake_tcc_kit('no-run', '', true, true)
	defer {
		os.rmdir_all(d) or {}
	}
	assert tcc_kit_for(d) == '', 'a tcc.exe that does not run here is no kit'
	assert make_var_for('CX_LIBTCC_DEFINE', d) == ''
}
