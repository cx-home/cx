module code

import os

// native_sign_walk_test.v — https://github.com/cx-home/cx-core-code/issues/473
// (slice S7b): a def that hands a big collection on signs it opaque (the lean
// rule, cx-core-code#371), yet its signing typed every item of the collection
// with native_ty first and threw that type away, and native_unit_of built the
// full signature again before it knew it would need it — at each def's first
// hot call (pc473-p1a's S6 profile: native_try_sign, native_sig_full and
// native_note, 1.2 M instructions a def tried on connector 75 at 3,000
// records). The lean shape is decided from the argument's top node, and the
// full signature is built only when the lean generation was refused.
// The bar: a def handed a map holding a 200-record list, which it gives to a
// host call, signs with fewer than 20 native_ty calls (over 400 before).

fn nsw_page() string {
	mut recs := []string{}
	for i in 1 .. 201 {
		recs << '{"id":"r${i}","n":${i},"ok":true}'
	}
	return '{"data":[' + recs.join(',') + ']}'
}

fn nsw_prog() string {
	return "[?lib 'cx-stdlib/json' as=json]
[?def is-map (\$v) [= [\$string [\$kind-of \$v]] \"map\"]]
[?let [= \$page [\$json:parse '${nsw_page()}']]
  [\$count [?to-sequence [?for [in \$k [\$range 1 100]] [where [\$is-map \$page]] [yield \$k]]]]]"
}

fn test_a_def_handing_a_big_map_on_signs_with_no_walk_of_its_items() {
	old := os.getenv('XDG_CACHE_HOME')
	dir := os.join_path(os.temp_dir(), 'cx-nsw-${os.getpid()}')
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
	caps_set_all()
	effects_trace_disable()
	// the def is one host call: the host-bound rule would refuse it (and its
	// lean generation with it); this test reads the signing of a def that
	// generates on the lean shape
	g_native_hostbound_off = true
	g_native_ty_n = 0
	g_native_ty_probe = true
	got := eval_code('', nsw_prog(), 'cx') or { 'ERR ${err.msg()}' }
	g_native_ty_probe = false
	g_native_hostbound_off = false
	n := g_native_ty_n
	assert got.trim_space() == '100', got
	assert n < 20, 'the def\'s signing called native_ty ${n} times (the 200-record list typed item by item)'
}
