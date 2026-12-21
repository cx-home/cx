module code

import os

// native_mark_dir_test.v — https://github.com/cx-home/cx-core-code/issues/473
// (slice S7a): a def's signing reads up to three cache marks (host-bound, even,
// kept), and each read built its path by string interpolation under
// os.cache_dir(), which reads the environment, runs a stat and a create-folder
// check every time: about 25 µs a read, 51 reads a run on connector 75 at 3,000
// records (pc473-p1a's S6 profile). The marks folder is resolved once a
// process — again only when the cache folder's environment variables change —
// and the 16-digit key is written by a hex helper. The file names do not
// change: a cache warmed by the build before reads the same files.

fn nmd_env(name string) (string, string, string) {
	old := os.getenv('XDG_CACHE_HOME')
	dir := os.join_path(os.temp_dir(), 'cx-nmd-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	os.setenv('XDG_CACHE_HOME', dir, true)
	return dir, old, os.getenv('HOME')
}

fn nmd_restore(dir string, old string, home string) {
	if old == '' {
		os.unsetenv('XDG_CACHE_HOME')
	} else {
		os.setenv('XDG_CACHE_HOME', old, true)
	}
	os.setenv('HOME', home, true)
	os.rmdir_all(dir) or {}
}

// the path main built: os.join_path over os.cache_dir() and the key in hex
fn nmd_main_hb(shash u64, sig []&NTy, held bool) string {
	k := ((shash ^ native_sig_hash(sig)) ^ native_seed_salt) * u64(1099511628211)
	return os.join_path(os.cache_dir(), 'cx-native', 'hb', if held {
		'${k:016x}h'
	} else {
		'${k:016x}'
	})
}

fn nmd_main_rf(shash u64, sig []&NTy, held bool, theld bool) string {
	k := ((shash ^ native_sig_hash(sig)) ^ native_refmark_build) * u64(1099511628211)
	return os.join_path(os.cache_dir(), 'cx-native', 'hb', if theld {
		'${k:016x}hrt'
	} else if held {
		'${k:016x}hr'
	} else {
		'${k:016x}r'
	})
}

fn nmd_check_names(tag string) {
	sigs := [[nty(.i64_)], [nty(.opq), nty(.str)], []&NTy{}]
	for shash in [u64(0x473), u64(1), u64(0xffffffffffffffff), u64(0x0123456789abcdef)] {
		for sig in sigs {
			for held in [false, true] {
				assert native_hb_path(shash, sig, held) == nmd_main_hb(shash, sig, held), '${tag}: host-bound mark ${shash:x} held ${held}'
				assert native_hb_path(shash ^ native_hb_even, sig, held) == nmd_main_hb(shash ^ native_hb_even,
					sig, held), '${tag}: even mark ${shash:x} held ${held}'
				for theld in [false, true] {
					assert native_rf_path(shash, sig, held, theld) == nmd_main_rf(shash, sig, held,
						theld), '${tag}: kept mark ${shash:x} held ${held} theld ${theld}'
				}
			}
		}
	}
}

fn test_a_mark_s_path_is_the_one_main_built() {
	dir, old, home := nmd_env('names')
	defer {
		nmd_restore(dir, old, home)
	}
	nmd_check_names('XDG_CACHE_HOME')
	// a trailing separator, as main's os.join_path trimmed it
	os.setenv('XDG_CACHE_HOME', dir + '/', true)
	nmd_check_names('XDG_CACHE_HOME/')
	// no XDG_CACHE_HOME: under HOME's .cache
	os.unsetenv('XDG_CACHE_HOME')
	os.setenv('HOME', dir, true)
	nmd_check_names('HOME')
	assert native_hb_path(u64(0x473), [nty(.i64_)], false).starts_with(os.join_path(dir, '.cache',
		'cx-native', 'hb'))
}

fn test_a_hundred_mark_reads_resolve_the_folder_once() {
	dir, old, home := nmd_env('once')
	defer {
		nmd_restore(dir, old, home)
	}
	sig := [nty(.i64_), nty(.opq)]
	n0 := g_native_mdir_n
	for i in 0 .. 100 {
		p := if i % 2 == 0 {
			native_hb_path(u64(i + 1), sig, i % 4 == 0)
		} else {
			native_rf_path(u64(i + 1), sig, false, false)
		}
		assert p.starts_with(os.join_path(dir, 'cx-native', 'hb')), p
	}
	assert g_native_mdir_n - n0 == 1, '100 mark reads resolved the marks folder ${g_native_mdir_n - n0} times'
	// the cache folder's variable changed in the process: the new folder,
	// resolved once again
	dir2 := dir + '-2'
	os.mkdir_all(dir2) or { panic(err) }
	defer {
		os.rmdir_all(dir2) or {}
	}
	os.setenv('XDG_CACHE_HOME', dir2, true)
	for i in 0 .. 10 {
		assert native_hb_path(u64(i + 1), sig, false).starts_with(os.join_path(dir2, 'cx-native',
			'hb'))
	}
	assert g_native_mdir_n - n0 == 2, 'a changed XDG_CACHE_HOME: ${g_native_mdir_n - n0} resolutions'
}
