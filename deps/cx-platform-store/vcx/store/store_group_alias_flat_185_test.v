module store

import code { caps_set_all, is_err_value }
import cx
import os
import time

// cx-platform-store#185 (the judge's design, step 1): one alias for each deleted address holds
// only if an alias write stays flat in the number of aliases under one prefix. ALIAS-FLAT-185
// reads, on a file:// store holding 1,000 / 8,000 / 64,000 aliases under one prefix, the next
// alias set + its flush (ms, bytes this thread allocated, bytes the store's files grew), one
// lookup, and the prefixed read of them all (the image's [deleted] text). Printed, not asserted.

fn af185_dir_bytes(root string) i64 {
	mut n := i64(0)
	for f in os.walk_ext(root, '') {
		if os.is_file(f) {
			n += os.file_size(f)
		}
	}
	return n
}

fn af185_addr(i int) string {
	return 'sha2-256:' + '${i:08x}'.repeat(8)
}

fn test_one_alias_set_after_many_under_one_prefix() {
	caps_set_all()
	root0 := os.join_path(os.temp_dir(), 'cx_af185_${os.getpid()}')
	os.rmdir_all(root0) or {}
	defer {
		os.rmdir_all(root0) or {}
	}
	pre := 'cx-group/deleted/g185/'
	for n in [1000, 8000, 64000] {
		root := os.join_path(root0, 's${n}')
		os.mkdir_all(root) or { panic(err) }
		j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
			cx.mk_string('acme')]) or { panic('open') }
		assert !is_err_value(j)
		jj, _, _ := jrn_get_open(j)
		mut ms := store_lookup(jj.store_id) or { panic('store') }
		store_flush_hold(mut ms)
		for i in 0 .. n {
			store_alias_set_local(mut ms, pre + af185_addr(i), '${i + 1}')
		}
		store_flush_release(mut ms) or { panic(err) }
		mut ms_ := []f64{}
		mut bs := []u64{}
		mut ds := []i64{}
		for k in 0 .. 5 {
			d0 := af185_dir_bytes(root)
			a0 := gc_thread_allocated()
			sw := time.new_stopwatch()
			store_flush_hold(mut ms)
			store_alias_set_local(mut ms, pre + af185_addr(n + k), '${n + k + 1}')
			store_flush_release(mut ms) or { panic(err) }
			ms_ << f64(sw.elapsed().microseconds()) / 1000.0
			bs << gc_thread_allocated() - a0
			ds << af185_dir_bytes(root) - d0
		}
		ms_.sort()
		bs.sort()
		ds.sort()
		a1 := gc_thread_allocated()
		sw1 := time.new_stopwatch()
		v := store_alias(ms, pre + af185_addr(n / 2)) or { '' }
		look_ms := f64(sw1.elapsed().microseconds()) / 1000.0
		look_b := gc_thread_allocated() - a1
		assert v == '${n / 2 + 1}'
		a2 := gc_thread_allocated()
		sw2 := time.new_stopwatch()
		all := store_alias_prefixed(ms, pre)
		all_ms := f64(sw2.elapsed().microseconds()) / 1000.0
		all_b := gc_thread_allocated() - a2
		assert all.len == n + 5
		println('ALIAS-FLAT-185: ${n} aliases under one prefix, the next alias set + flush ${ms_[2]:.2f} ms ${bs[2]} B allocated, files +${ds[2]} B (median of 5; ms ${ms_}); a lookup ${look_ms:.3f} ms ${look_b} B; the prefixed read of all ${all.len}: ${all_ms:.2f} ms ${all_b} B')
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	}
}
