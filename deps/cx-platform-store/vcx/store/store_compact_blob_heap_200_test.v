module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(int, &C.rusage) int

$if macos {
	#include <libproc.h>
}

struct C.rusage_info_v4 {
	ri_lifetime_max_phys_footprint u64
}

fn C.proc_pid_rusage(pid int, flavor int, buf voidptr) int

// https://github.com/cx-home/cx-platform-store/issues/200 (part 2): a sweep of staged blobs
// (delete-doc + delete-alias of each) crosses the file store's compaction while blobs are
// still live, and the compaction (store_cxpack_compact) held every live object's bytes at
// once to write the new pack: +3.8 MB peak for 60 blobs of 65,400 B (box-1 m200t, store
// 6862a2af). The rewrite now reads each live object from the packs as it writes it.

const cb200_n = 60

fn cb200_maxrss() i64 {
	mut r := C.rusage{}
	C.getrusage(0, &r)
	$if macos {
		return r.ru_maxrss
	} $else {
		return r.ru_maxrss * 1024
	}
}

// https://github.com/cx-home/cx-platform-store/issues/207: the peak phys_footprint (dirty and
// compressed pages) is printed beside the maxrss the test asserts, which also counts the test
// binary's own code pages run for the first time in the sweep (~0.44 MB by vmmap). 0 off macOS.
fn cb200_peak_footprint() i64 {
	$if macos {
		mut r := C.rusage_info_v4{}
		if C.proc_pid_rusage(C.getpid(), C.RUSAGE_INFO_V4, voidptr(&r)) == 0 {
			return i64(r.ri_lifetime_max_phys_footprint)
		}
	}
	return 0
}

fn cb200_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_cb200_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn cb200_open(url string) cx.Node {
	h := store_stdlib_builtin('store-open-opts', [cx.mk_string(url),
		cx.mk_map([sw_kv('durability', cx.mk_string('none'))])]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	return h
}

fn cb200_call(name string, args []cx.Node) cx.Node {
	r := store_stdlib_builtin(name, args) or { panic(name) }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return r
}

// cb200_text — the issue's program's blob: 600 copies of a 109-byte line (65,400 B), its
// number in front
fn cb200_text(i int) string {
	line := 'record id=0000000 name=some-name-of-a-record updated_at=2026-12-13T00:00:00Z address=sha256:0123456789abcdef '
	return '${i}' + line.repeat(600)
}

// cb200_put — n blobs, each with its alias stage/<i>; answers their keys
fn cb200_put(h cx.Node, n int) []string {
	mut keys := []string{}
	for i in 1 .. n + 1 {
		k := cb200_call('store-put-blob', [h, cx.mk_string(cb200_text(i))])
		key := store_arg_str(k) or { '' }
		cb200_call('store-set-alias', [h, cx.mk_string('stage/${i}'), cx.mk_string(key)])
		keys << key
	}
	return keys
}

fn cb200_sweep(h cx.Node, keys []string, upto int) {
	for i in 1 .. upto + 1 {
		cb200_call('store-delete-doc', [h, cx.mk_string(keys[i - 1])])
		cb200_call('store-delete-alias', [h, cx.mk_string('stage/${i}')])
	}
}

fn test_a_sweep_that_compacts_holds_no_copy_of_the_live_blobs_200() {
	// https://github.com/cx-home/cx-platform-store/issues/207: the collector's headroom is pinned at
	// 2 MB, and one collection takes the pin. Left to itself the headroom follows the cost of the
	// collector's cycles, so the same binary read 606,208-1,245,184 B by start-up phase alone
	// (pinned: 786,432-819,200 B). A compaction that keeps the live blobs still reads +3.9 MB;
	// from a 3 MB pin up that reading falls, so 2 MB is the largest pin that keeps this guard whole
	gc_pin_headroom_mb(2)
	gc_collect()
	caps_set_all()
	root := cb200_root('heap')
	defer {
		os.rmdir_all(root) or {}
	}
	h := cb200_open('file://${root}/s')
	ms := store_for_guard(h) or { panic('no store') }
	keys := cb200_put(h, cb200_n)
	for i, k in keys {
		got := cb200_call('store-get-blob', [h, cx.mk_string(k)])
		assert store_blob_octets(got).len == cb200_text(i + 1).len
	}
	f0 := cb200_peak_footprint()
	r0 := cb200_maxrss()
	c0 := ms.compactions
	cb200_sweep(h, keys, cb200_n)
	r1 := cb200_maxrss()
	f1 := cb200_peak_footprint()
	grew := r1 - r0
	eprintln('  cb200: ${cb200_n} x 65,400 B blobs, sweep: compactions ${ms.compactions - c0}, maxrss ${r0} -> ${r1} B (+${grew}), peak footprint +${f1 - f0} B')
	assert ms.compactions > c0, 'the sweep did not reach a compaction: the test does not read the path'
	assert grew <= 1024 * 1024, 'the sweep of ${cb200_n} blobs of 65,400 B grew maxrss ${grew} B (bound 1 MB): the compaction holds the live blobs'
}

fn test_a_compaction_mid_sweep_keeps_every_live_blob_200() {
	caps_set_all()
	root := cb200_root('keep')
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	mut h := cb200_open(url)
	ms := store_for_guard(h) or { panic('no store') }
	keys := cb200_put(h, cb200_n)
	c0 := ms.compactions
	cb200_sweep(h, keys, 40)
	assert ms.compactions > c0, 'no compaction in 40 of 60 deletes'
	cb200_call('store-close', [h])
	h = cb200_open(url)
	for i in 1 .. cb200_n + 1 {
		got := store_stdlib_builtin('store-get-blob', [h, cx.mk_string(keys[i - 1])]) or {
			panic('get')
		}
		a := store_stdlib_builtin('store-get-alias', [h, cx.mk_string('stage/${i}')]) or {
			panic('alias')
		}
		if i <= 40 {
			assert is_err_value(got) || store_blob_octets(got) != cb200_text(i), 'deleted blob ${i} still reads after the reopen'
		} else {
			assert !is_err_value(got), 'live blob ${i} lost by the compaction: ${render_canonical(got)}'
			assert store_blob_octets(got) == cb200_text(i), 'live blob ${i} reads other bytes after the compaction'
			assert (store_arg_str(a) or { '' }) == keys[i - 1], 'alias stage/${i} lost by the compaction'
		}
	}
}
