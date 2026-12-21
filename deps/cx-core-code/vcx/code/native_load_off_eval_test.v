module code

import os
import time
import hash.fnv1a
import dl

// native_load_off_eval_test.v — cx-platform-flow#46 B1: an evaluating thread
// never waits for a library load. On a busy box a native library's dlopen
// took 0.5-2.0 s and loads queue on dyld's lock; the flow host's main thread,
// inside a sched callback with core's serve gate closed, reached a def's
// first call turned native from the cache (native_try_x -> native_build ->
// native_load_x -> native_dlsym) and waited in that queue, so every request
// waited (run-8 sample: 1,201 of 2,569 samples in dlopen_from ->
// __ulock_wait2). The delay here is a real one at the load: the cached
// library's initializer sleeps 3 s, and dyld runs initializers inside
// dlopen with its lock held — the very wait, no knob in the product.
// The bar: the def's first call answers under 1,000 ms (today 3 s), the
// call runs on the tier it has (the compiled tree), and the library is
// published when its load is in.

const nloe_delay_s = 3

fn nloe_cache(name string) (string, string) {
	old := os.getenv('XDG_CACHE_HOME')
	dir := os.join_path(os.temp_dir(), 'cx-nloe-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.setenv('XDG_CACHE_HOME', dir, true)
	return dir, old
}

fn nloe_restore(dir string, old string) {
	if old == '' {
		os.unsetenv('XDG_CACHE_HOME')
	} else {
		os.setenv('XDG_CACHE_HOME', old, true)
	}
	os.rmdir_all(dir) or {}
}

// nloe_lib_path: where native_load_x looks for SRC's optimizing library
fn nloe_lib_path(src string) string {
	k := fnv1a.sum64_string(src + native_cflags)
	key := '${k:016x}'
	udir := native_unit_dir(os.join_path(os.cache_dir(), 'cx-native'), key)
	os.mkdir_all(udir) or { panic(err) }
	return os.join_path(udir, '${key}${dl.get_shared_library_extension()}')
}

// nloe_put_lib builds SRC with cc into the cache as its optimizing library;
// a SLOW one's initializer sleeps nloe_delay_s inside dlopen
fn nloe_put_lib(src string, slow bool) string {
	lib := nloe_lib_path(src)
	extra := if slow {
		'\n#include <unistd.h>\n__attribute__((constructor)) static void nloe_slow(void) { sleep(${nloe_delay_s}); }\n'
	} else {
		''
	}
	cfile := lib + '.src.c'
	os.write_file(cfile, src + extra) or { panic(err) }
	cc := os.getenv_opt('CC') or { 'cc' }
	r := os.execute('${os.quoted_path(cc)} ${native_cflags} -o ${os.quoted_path(lib)} ${os.quoted_path(cfile)}')
	assert r.exit_code == 0, 'cc: ${r.output}'
	os.rm(cfile) or {}
	return lib
}

// nloe_def: a def whose slot reads building, as native_try_x leaves it
// before its first-call build
fn nloe_def() &CompiledDef {
	cd := &CompiledDef{}
	native_state_set(cd, 1)
	return cd
}

// nloe_published waits (off the timed part) for the def's function
fn nloe_published(cd &CompiledDef) int {
	t0 := time.ticks()
	for native_state(cd) == 1 && time.ticks() - t0 < (nloe_delay_s + 20) * 1000 {
		time.sleep(5 * time.millisecond)
	}
	return native_state(cd)
}

fn nloe_write(name string, line string) {
	if d := os.getenv_opt('NLOE_OUT') {
		mut f := os.open_append(os.join_path(d, 'nloe.txt')) or { return }
		f.writeln('${name} ${line}') or {}
		f.close()
	}
}

// the def turned native from the cache (disk): its first call meets its
// library on disk, and the library's load takes 3 s
fn test_a_first_call_does_not_wait_for_its_slow_library_load() {
	dir, old := nloe_cache('own')
	defer {
		nloe_restore(dir, old)
	}
	src := 'int cxn_main(void) { return ${os.getpid()} + 1; }\n'
	nloe_put_lib(src, true)
	cd := nloe_def()
	t0 := time.ticks()
	native_build_first(cd, src, false, true)
	ms := time.ticks() - t0
	st := nloe_published(cd)
	nloe_write('own', 'first_call_ms=${ms} state=${st} tier=${cd.native.tier}')
	assert ms < 1000, 'the first call waited ${ms} ms for its library load (bar < 1000)'
	assert st == 2, 'the library is published when its load is in (state ${st})'
	assert cd.native.tier == 2 && !isnil(cd.native.f)
}

// another thread (the swapper, a [par] worker's build) sits in a slow dlopen
// holding dyld's lock; the evaluator's def meets its own library on disk,
// a quick one to load, and queued behind it
fn test_a_first_call_does_not_queue_behind_another_threads_slow_load() {
	dir, old := nloe_cache('queue')
	defer {
		nloe_restore(dir, old)
	}
	slow := 'int cxn_main(void) { return ${os.getpid()} + 2; }\n'
	src := 'int cxn_main(void) { return ${os.getpid()} + 3; }\n'
	slib := nloe_put_lib(slow, true)
	nloe_put_lib(src, false)
	th := spawn native_dlsym(slib)
	// the other load is inside its initializer, dyld's lock held
	time.sleep(300 * time.millisecond)
	cd := nloe_def()
	t0 := time.ticks()
	native_build_first(cd, src, false, true)
	ms := time.ticks() - t0
	st := nloe_published(cd)
	th.wait() or {}
	nloe_write('queue', 'first_call_ms=${ms} state=${st} tier=${cd.native.tier}')
	assert ms < 1000, 'the first call waited ${ms} ms behind another thread\'s load (bar < 1000)'
	assert st == 2, 'the library is published when its load is in (state ${st})'
}

// a unit with no library on disk that libtcc builds in memory (no file, no
// dlopen) while another thread sits in a slow dlopen: tcc's relocation
// resolves the unit's libc symbols through dlsym, which takes dyld's lock
fn test_a_first_call_built_in_memory_does_not_queue_behind_a_slow_load() {
	dir, old := nloe_cache('mem')
	defer {
		nloe_restore(dir, old)
	}
	slow := 'int cxn_main(void) { return ${os.getpid()} + 4; }\n'
	src := 'extern unsigned long strlen(const char *s);\nint cxn_main(void) { return (int)strlen("${os.getpid()}") + 5; }\n'
	slib := nloe_put_lib(slow, true)
	th := spawn native_dlsym(slib)
	time.sleep(300 * time.millisecond)
	cd := nloe_def()
	t0 := time.ticks()
	native_build_first(cd, src, false, true)
	ms := time.ticks() - t0
	st := nloe_published(cd)
	th.wait() or {}
	nloe_write('mem', 'first_call_ms=${ms} state=${st} tier=${cd.native.tier} tcc_mem=${native_tcc_mem_on() && native_tcc_dir() != ''}')
	assert ms < 1000, 'the first call waited ${ms} ms behind another thread\'s load (bar < 1000)'
}

// case 4 (design-flow46a 22:03): the field's red is many units — a flow
// host loads 13-48 libraries, and up to 17 loads sat queued in one sampled
// host. One turn makes the first call of 40 defs whose libraries are on
// disk while the first load holds dyld's lock 3 s, so every load waits
// ~3 s: the 40 first calls finish under 1,000 ms in total (a 50 ms wait a
// unit read 40 x 50 = 2,000 ms), and every library is published after.
const nloe_units = 40

fn test_forty_first_calls_in_one_turn_do_not_add_up_while_loads_wait() {
	dir, old := nloe_cache('forty')
	defer {
		nloe_restore(dir, old)
	}
	mut srcs := []string{}
	for i in 0 .. nloe_units {
		src := 'int cxn_main(void) { return ${os.getpid()} + ${100 + i}; }\n'
		// the first library's initializer holds dyld's lock 3 s; the
		// other 39 queue behind it
		nloe_put_lib(src, i == 0)
		srcs << src
	}
	mut cds := []&CompiledDef{}
	t0 := time.ticks()
	for src in srcs {
		cd := nloe_def()
		native_build_first(cd, src, false, true)
		cds << cd
	}
	ms := time.ticks() - t0
	mut published := 0
	for cd in cds {
		if nloe_published(cd) == 2 {
			published++
		}
	}
	nloe_write('forty', 'turn_ms=${ms} published=${published} of ${nloe_units}')
	assert ms < 1000, '${nloe_units} first calls took ${ms} ms in one turn (bar < 1000)'
	assert published == nloe_units, 'published ${published} of ${nloe_units}'
}
