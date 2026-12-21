module main

import os

// abi_host_safe_region_test.v — cx-private#834: a host runtime that owns the
// collector's suspend signal and keeps threads outside libcx while collections
// run must not hang a stop-the-world. The probe (tests/abi/host_safe_region_probe.c)
// is a C host: on linux it installs a swallowing handler on vgc's suspend
// signal the way a Go runtime does, spins host threads between libcx calls and
// churns conversions so collections fire; a watchdog turns the hang into exit 2.
// The contract it grades is spec/03-approved/core/abi.md §1.5.6 (the host side
// of a call is a GC-safe region; a handle is a root until its close).
//
// This lane needs the libcx this tree built (vcx/target/libcx.dylib or .so —
// `make build-vcx` leaves it there; CI builds it before `make test-vcx`) and a
// C compiler; without either it SKIPS with the reason (#318: an absent
// prerequisite is counted separately, never as a failure).

fn repo_root() string {
	return os.dir(@VMODROOT)
}

fn test_host_safe_region_probe() {
	root := repo_root()
	target := os.join_path(root, 'vcx', 'target')
	lib := if os.exists(os.join_path(target, 'libcx.dylib')) {
		os.join_path(target, 'libcx.dylib')
	} else if os.exists(os.join_path(target, 'libcx.so')) {
		os.join_path(target, 'libcx.so')
	} else {
		''
	}
	if lib == '' {
		eprintln('SKIP: no built libcx in ${target} (make build-vcx first)')
		return
	}
	cc := os.find_abs_path_of_executable('cc') or {
		eprintln('SKIP: no C compiler (cc) on PATH')
		return
	}
	src := os.join_path(root, 'tests', 'abi', 'host_safe_region_probe.c')
	assert os.exists(src), 'probe source missing: ${src}'
	bin := os.join_path(target, 'host_safe_region_probe')
	inc := os.join_path(root, 'include')
	rpath := '-Wl,-rpath,${target}'
	build :=
		os.execute('${os.quoted_path(cc)} -std=c11 -O1 -g -pthread -I ${os.quoted_path(inc)} ${os.quoted_path(src)} -L ${os.quoted_path(target)} -lcx ${rpath} -o ${os.quoted_path(bin)} 2>&1')
	assert build.exit_code == 0, 'probe build failed:\n${build.output}'
	lib_var := $if macos { 'DYLD_LIBRARY_PATH' } $else { 'LD_LIBRARY_PATH' }
	// VGC_NEXT_GC_MB=4 pins the pacer so collections fire every 4 MB of growth
	// — many stop-the-worlds across the parkers' time outside the library.
	cmd := 'env ${lib_var}=${os.quoted_path(target)} VGC_NEXT_GC_MB=4 PROBE_ITERS=1500 PROBE_PARKERS=4 PROBE_TIMEOUT=120 ${os.quoted_path(bin)} 2>&1'
	res := os.execute(cmd)
	assert res.exit_code == 0, 'host_safe_region_probe exit ${res.exit_code} (2 = a stop-the-world waited on a host thread it could not stop — the #834 hang):\n${res.output}'
	assert res.output.contains('RESULT ok'), 'probe output: ${res.output}'
	println(res.output.trim_space())
}
