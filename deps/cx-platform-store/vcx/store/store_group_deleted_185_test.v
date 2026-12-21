module store

import code { caps_set_all, is_err_value }
import cx
import os
import time

// cx-platform-store#185: a group delete's cost must not grow with the deletes before it. The
// deleted set is a map loaded once a process over append-only chunks of 128 entries
// (cx-group/deleted/<group>/c<k>); GROUP-DELETED-185 reads, on a file:// store after 1,000 /
// 8,000 / 64,000 deletes with the map loaded, the next delete (bytes this thread allocated,
// bytes of the aliases it put, aliases written) and a lookup's bytes, asserted at 64,000 within
// 4x of 1,000; the ms, the load, the image's [deleted] text and an install of n (the delete-doc
// itself not included) printed (ms read on box-p).

fn gd185_addr(i int) string {
	return 'sha2-256:' + '${i:08x}'.repeat(8)
}

fn gd185_store(root string) (cx.Node, &MemStore) {
	caps_set_all()
	os.mkdir_all(root) or { panic(err) }
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j)
	jj, _, _ := jrn_get_open(j)
	ms := store_lookup(jj.store_id) or { panic('store') }
	return j, ms
}

struct Gd185Cost {
	b      u64 // allocated by the next delete (map + chunk + flush)
	put    int // bytes of the alias values the delete put
	writes int // aliases written
	ms     f64
	look_b u64
	look   f64
}

fn test_a_group_delete_does_not_grow_with_the_deletes_before_it() {
	root0 := os.join_path(os.temp_dir(), 'cx_gd185_${os.getpid()}')
	os.rmdir_all(root0) or {}
	defer {
		os.rmdir_all(root0) or {}
	}
	g := 'g185'
	sizes := [1000, 8000, 64000]
	mut cs := []Gd185Cost{}
	for n in sizes {
		root := os.join_path(root0, 's${n}')
		j, msp := gd185_store(root)
		mut ms := unsafe { msp }
		store_flush_hold(mut ms)
		for i in 0 .. n {
			grp_del_put(mut ms, g, gd185_addr(i), u64(i + 1), true)
		}
		store_flush_release(mut ms) or { panic(err) }
		// the load, once in a process: forget the map and read it back from the chunks
		ms.grp_del.delete(g)
		a9 := gc_thread_allocated()
		sw9 := time.new_stopwatch()
		store_lock_enter(mut ms)
		grp_del_load(mut ms, g)
		store_lock_exit(mut ms)
		load_ms := f64(sw9.elapsed().microseconds()) / 1000.0
		load_b := gc_thread_allocated() - a9
		mut bs := []u64{}
		mut ps := []int{}
		mut ws := []int{}
		mut tms := []f64{}
		for k in 0 .. 5 {
			a0 := gc_thread_allocated()
			sw := time.new_stopwatch()
			store_flush_hold(mut ms)
			w0 := ms.alias_dirty.len
			grp_del_put(mut ms, g, gd185_addr(n + k), u64(n + k + 1), true)
			mut put := 0
			for name in ms.alias_dirty[w0..] {
				put += name.len + (store_alias(ms, name) or { '' }).len
			}
			ws << ms.alias_dirty.len - w0
			ps << put
			ms.flush_dirty = true
			store_flush_release(mut ms) or { panic(err) }
			tms << f64(sw.elapsed().microseconds()) / 1000.0
			bs << gc_thread_allocated() - a0
		}
		bs.sort()
		ps.sort()
		ws.sort()
		tms.sort()
		store_lock_enter(mut ms)
		a1 := gc_thread_allocated()
		sw1 := time.new_stopwatch()
		at := grp_del_at(mut ms, g, gd185_addr(n / 2))
		look := f64(sw1.elapsed().microseconds()) / 1000.0
		look_b := gc_thread_allocated() - a1
		assert at == u64(n / 2 + 1)
		a2 := gc_thread_allocated()
		sw2 := time.new_stopwatch()
		list := grp_del_list(mut ms, g)
		list_ms := f64(sw2.elapsed().microseconds()) / 1000.0
		list_b := gc_thread_allocated() - a2
		store_lock_exit(mut ms)
		assert list.starts_with('${gd185_addr(0)}@1 ')
		assert list.ends_with(' ${gd185_addr(n + 4)}@${n + 5}')
		// the install of an image of the n + 5 deletes on a fresh store: each address looked
		// up and put through the map, the chunks written as they fill and the last at the end
		root2 := os.join_path(root0, 'i${n}')
		j2, msp2 := gd185_store(root2)
		mut ms2 := unsafe { msp2 }
		a3 := gc_thread_allocated()
		sw3 := time.new_stopwatch()
		store_flush_hold(mut ms2)
		for it in list.split(' ') {
			a, i := grp_deleted_split(it)
			if grp_del_at(mut ms2, g, a) < i {
				grp_del_put(mut ms2, g, a, i, false)
			}
		}
		grp_del_flush(mut ms2, g)
		ms2.flush_dirty = true
		store_flush_release(mut ms2) or { panic(err) }
		inst_ms := f64(sw3.elapsed().microseconds()) / 1000.0
		inst_b := gc_thread_allocated() - a3
		ms2.grp_del.delete(g)
		store_lock_enter(mut ms2)
		assert grp_del_list(mut ms2, g) == list
		store_lock_exit(mut ms2)
		journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		cs << Gd185Cost{bs[2], ps[2], ws[2], tms[2], look_b, look}
		println('GROUP-DELETED-185: after ${n} deletes, the next delete ${tms[2]:.2f} ms ${bs[2]} B allocated, ${ps[2]} B put, ${ws[2]} alias written (median of 5); a lookup ${look:.4f} ms ${look_b} B; the load (once in a process) ${load_ms:.2f} ms ${load_b} B; the image text of ${n + 5}: ${list_ms:.2f} ms ${list_b} B, ${list.len} B; an install of them ${inst_ms:.2f} ms ${inst_b} B')
	}
	assert cs[2].writes == 1 && cs[0].writes == 1, 'a delete writes ${cs[2].writes} aliases at ${sizes[2]}'
	assert cs[2].b <= 4 * cs[0].b, 'a delete after ${sizes[2]} allocates ${cs[2].b} B, after ${sizes[0]} ${cs[0].b} B (grows with the deletes before it)'
	assert cs[2].put <= 4 * cs[0].put, 'a delete after ${sizes[2]} puts ${cs[2].put} B, after ${sizes[0]} ${cs[0].put} B (grows with the deletes before it)'
	assert cs[2].look_b <= 4 * cs[0].look_b, 'a lookup after ${sizes[2]} allocates ${cs[2].look_b} B, after ${sizes[0]} ${cs[0].look_b} B'
}

// a store an older build wrote: its one list alias is read at the load beside the chunks
// (the larger index of an address kept) and never rewritten; a group named g/x's aliases
// under g's prefix are not g's
fn test_the_old_deleted_list_alias_is_read_beside_the_chunks() {
	root0 := os.join_path(os.temp_dir(), 'cx_gd185o_${os.getpid()}')
	os.rmdir_all(root0) or {}
	defer {
		os.rmdir_all(root0) or {}
	}
	g := 'g185o'
	j, msp := gd185_store(root0)
	mut ms := unsafe { msp }
	a, b, c, d := gd185_addr(1), gd185_addr(2), gd185_addr(3), gd185_addr(4)
	old := '${a}@3 ${b}@5 ${c}@6'
	store_flush_hold(mut ms)
	store_alias_set_local(mut ms, grp_deleted_alias + g, old)
	store_alias_set_local(mut ms, grp_deleted_alias + g + '/x', '${d}@2')
	store_alias_set_local(mut ms, grp_deleted_alias + g + '/x/c0', '${d}@7')
	// groups named g/c0 and g/0: their old list aliases are not g's chunks
	store_alias_set_local(mut ms, grp_deleted_alias + g + '/c0', '${b}@99')
	store_alias_set_local(mut ms, grp_deleted_alias + g + '/0', '${b}@98')
	store_flush_release(mut ms) or { panic(err) }
	store_flush_hold(mut ms)
	assert grp_del_at(mut ms, g, a) == 3
	assert grp_del_at(mut ms, g, c) == 6
	assert grp_del_at(mut ms, g, d) == 0
	assert grp_del_list(mut ms, g) == old
	grp_del_put(mut ms, g, c, 9, true)
	grp_del_put(mut ms, g, d, 10, true)
	grp_del_put(mut ms, g, a, 2, true) // an earlier index of a recorded address: the later stands
	store_flush_release(mut ms) or { panic(err) }
	assert (store_alias(ms, grp_deleted_alias + g) or { '' }) == old
	ms.grp_del.delete(g)
	store_flush_hold(mut ms)
	assert grp_del_at(mut ms, g, a) == 3
	assert grp_del_at(mut ms, g, b) == 5
	assert grp_del_at(mut ms, g, c) == 9
	assert grp_del_at(mut ms, g, d) == 10
	assert grp_del_list(mut ms, g) == '${a}@3 ${b}@5 ${c}@9 ${d}@10'
	assert grp_del_list(mut ms, g + '/x') == '${d}@2'
	assert grp_del_list(mut ms, g + '/c0') == '${b}@99'
	assert grp_del_list(mut ms, g + '/0') == '${b}@98'
	// a repeated delete moves its address to the end, as the list did; chunks past 128 entries
	grp_del_put(mut ms, g, b, 11, true)
	for i in 100 .. 400 {
		grp_del_put(mut ms, g, gd185_addr(i), u64(i), true)
	}
	store_flush_release(mut ms) or { panic(err) }
	want := grp_del_list(mut ms, g)
	assert want.starts_with('${a}@3 ${c}@9 ${d}@10 ${b}@11 ')
	ms.grp_del.delete(g)
	store_lock_enter(mut ms)
	assert grp_del_list(mut ms, g) == want
	store_lock_exit(mut ms)
	assert (store_alias(ms, grp_del_chunk_key(g, 2)) or { '' }) != ''
	assert (store_alias(ms, grp_del_chunk_key(g, 3)) or { '' }) == ''
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}
