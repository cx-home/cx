module store

import code { caps_set_all, new_env }
import cx
import cxstore
import os
import time

// store_doc_warm_get_174_diag_test.v — https://github.com/cx-home/cx-platform-store/issues/174
// piece (2) (judge 07:42): the warmth a wide load gives up, read, not hidden — a repeated
// get-doc of the 12,000-child index with the wide rule OFF (every page filled, the repeats hit
// the page cache) and ON (store_page_cache_wide: the repeats read the pack), in alternating
// pairs on one store. Census only (no assert); CX_T174_OUT=<file> gets the lines.

fn swg_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn swg_index(n int) cx.Node {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n}'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	d := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	return d.elements[0]
}

// swg_get_ms answers each get's ms and allocated MB (vgc; 0 elsewhere)
fn swg_get_ms(h cx.Node, address string, reps int) ([]f64, []f64) {
	mut ms := []f64{}
	mut mb := []f64{}
	for _ in 0 .. reps {
		mut env := new_env()
		a0 := gc_total_allocated()
		t := time.sys_mono_now()
		store_stdlib_builtin_env('store-get-doc', [h, cx.mk_string(address)], mut env) or {
			panic('get')
		}
		ms << f64(time.sys_mono_now() - t) / 1e6
		mb << f64(gc_total_allocated() - a0) / 1e6
	}
	return ms, mb
}

fn swg_load1() string {
	r := os.execute('sysctl -n vm.loadavg')
	f := r.output.trim_space().trim('{} ').split(' ')
	return if f.len > 0 { f[0] } else { '?' }
}

fn swg_med(xs []f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_warm_repeated_get_doc_with_the_wide_rule_off_and_on_174() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_swg174_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		cxstore.set_load_wide_at(store_page_cache_wide)
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	mut ms := store_for_guard(h) or { panic('guard') }
	address := (store_stdlib_builtin('store-put-doc', [h, swg_index(12000)]) or {
		panic('put')
	}).string_value()
	gets := 9 // a get per arm: 1 cold (empty page cache), 2 the second sight, 3..9 warm
	mut off_all := []f64{}
	mut on_all := []f64{}
	mut off_2nd := []f64{}
	mut on_2nd := []f64{}
	for pair in 0 .. 5 {
		order := if pair % 2 == 0 { [0, 1] } else { [1, 0] }
		for arm in order {
			ms.obj_cache = map[string][]u8{}
			gc_collect()
			wide_at := if arm == 0 { 0 } else { store_page_cache_wide }
			cxstore.set_load_wide_at(wide_at)
			arm_name := if arm == 0 { 'off' } else { 'on' }
			xs, ys := swg_get_ms(h, address, gets)
			warm := xs[2..]
			swg_say('WARM-174 pair=${pair} wide=${arm_name} load1 ${swg_load1()} get1 ${xs[0]:.2f} ms ${ys[0]:.2f} MB, get2 ${xs[1]:.2f} ms ${ys[1]:.2f} MB, gets 3..9 median ${swg_med(warm):.2f} ms ${swg_med(ys[2..]):.2f} MB, cache=${ms.obj_cache.len}')
			if arm == 0 {
				off_all << warm
				off_2nd << xs[1]
			} else {
				on_all << warm
				on_2nd << xs[1]
			}
		}
	}
	off := swg_med(off_all)
	on := swg_med(on_all)
	swg_say('WARM-174 n=12000 repeated get-doc, gets 3..9 median of 5 pairs: wide off ${off:.2f} ms, on ${on:.2f} ms (${(on / off - 1.0) * 100.0:.1f} %; within 10 % owed); get2 median off ${swg_med(off_2nd):.2f} ms, on ${swg_med(on_2nd):.2f} ms')
	store_stdlib_builtin('store-close', [h]) or {}
}
