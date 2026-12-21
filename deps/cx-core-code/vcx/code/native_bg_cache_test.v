module code

import os

// native_bg_cache_test.v — cx-core-code#145: native_build_bg, a cold run's
// background build, collects once when it publishes a function it compiled
// (what the sign, the generation and the C compiler left sits under the
// collector's goal). A library it finds in the on-disk cache is not a build:
// collecting there made cli_umbrella_test's
// test_cx_par_workers_cold_run_peaks_as_its_warm_run_does flaky on any core —
// a warm [par] run whose worker reached a def before its learned shape loaded
// the cached library through native_build_bg and traced
// 'cx-native: collected after a build', which the warm half refuses.

fn test_a_background_build_collects_after_a_compile_and_not_after_a_cache_load() {
	old := os.getenv('XDG_CACHE_HOME')
	dir := os.join_path(os.temp_dir(), 'cx-nbg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.setenv('XDG_CACHE_HOME', dir, true)
	defer {
		if old == '' {
			os.unsetenv('XDG_CACHE_HOME')
		} else {
			os.setenv('XDG_CACHE_HOME', old, true)
		}
		os.rmdir_all(dir) or {}
	}
	// a source no other run built: the empty cache compiles it
	src := 'int cxn_main(void) { return ${os.getpid()}; }\n'
	c0 := g_native_bg_collects
	a := &CompiledDef{}
	native_build_bg(a, src)
	assert native_state(a) == 2, 'the compiled function is published'
	assert g_native_bg_collects == c0 + 1, 'a build that compiled collects once'
	b := &CompiledDef{}
	native_build_bg(b, src)
	assert native_state(b) == 2, 'the cached function is published'
	assert g_native_bg_collects == c0 + 1, 'a library loaded from the cache is no build: no collection (${g_native_bg_collects - c0} after two)'
}
