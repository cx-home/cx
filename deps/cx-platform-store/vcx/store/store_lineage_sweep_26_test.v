module store

// cx-platform-store#26: a lineage seal's publish names the segment files the
// sidecar no longer names (the segments a merge replaced, a dropped seal's
// leftovers) and hands them to a worker; it removes none on the committing
// thread (lin_sweep_paths is the list the worker got). The files are gone once the worker is joined: by the next publish,
// by a close. The publish removed them itself, and a merged segment grows
// with the table: in a 10,000,000-row w26 (box-2, calls of 10,000) the
// committing thread's time in the store grows from 1,450 to 1,733 ms a 6 s
// window between 1.5 and 5 million rows, and 213 of the 283 are unlink under
// store_lineage_seal_publish.
import code { caps_set_all }
import cx
import os

fn lsw_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn lsw_ms(n cx.Node) &MemStore {
	ms, _, ok := store_get_open(n)
	assert ok
	return ms
}

fn lsw_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	lsw_call('store-put-docs', [h, store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])])
}

fn lsw_segments(dir string, prefix string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(prefix) && !e.contains('.tmp') {
			out << e
		}
	}
	out.sort()
	return out
}

fn test_a_publish_hands_its_removals_to_a_worker() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_lin_sweep_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms := lsw_ms(h)
	assert ms.lineage_active && ms.lineage_path != ''
	lsw_put(h, 0, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	ldir := os.dir(ms.lineage_path)
	prefix := store_lin_prefix(ms)
	assert ms.lin_cold.names.len > 0
	// a publish with nothing to remove starts no worker
	store_lineage_sweep_join(mut ms)
	sw0 := ms.lin_sweeps
	lsw_put(h, 50, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	assert ms.lin_sweeps == sw0, 'a publish with nothing to remove started a worker'
	for e in lsw_segments(ldir, prefix) {
		assert e in ms.lin_cold.names
	}

	// segment files the sidecar does not name: a dropped seal's leftover and
	// a merged-away segment look the same to the publish
	stale := [prefix + '90000001', prefix + '90000002', prefix + '90000003']
	for s in stale {
		os.write_file(os.join_path(ldir, s), 'a segment a merge replaced') or { panic(err) }
	}
	// (a publish lists its directory once an open, store_commit_list_26_test.v:
	// these files stand for what a listing finds, so each publish below lists)
	ms.lin_listed = false
	lsw_put(h, 100, 50)
	p := store_lineage_seal_prep(mut ms, false)
	assert p.ok
	store_lineage_seal_publish(mut ms, p, ms.refs_crc, false)
	assert ms.lin_sweeps == sw0 + 1, 'the publish started ${ms.lin_sweeps - sw0} worker(s) for its removals'
	mut handed := []string{}
	for q in ms.lin_sweep_paths {
		handed << os.base(q)
	}
	handed.sort()
	assert handed == stale, 'the worker was handed ${handed}, the files the sidecar does not name are ${stale}'
	// joined: every file the sidecar does not name is gone, every one it names stands
	store_lineage_sweep_join(mut ms)
	for e in lsw_segments(ldir, prefix) {
		assert e in ms.lin_cold.names, 'a segment the sidecar does not name outlives the joined sweep: ${e}'
	}
	for n in ms.lin_cold.names {
		assert os.exists(os.join_path(ldir, n)), 'the sweep removed a named segment: ${n}'
	}

	// the next publish joins the sweep before it (one worker at a time), and
	// a close joins the last
	for s in stale {
		os.write_file(os.join_path(ldir, s), 'again') or { panic(err) }
	}
	ms.lin_listed = false
	lsw_put(h, 150, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	sw1 := ms.lin_sweeps
	os.write_file(os.join_path(ldir, stale[0]), 'once more') or { panic(err) }
	ms.lin_listed = false
	lsw_put(h, 200, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	assert ms.lin_sweeps == sw1 + 1
	named := ms.lin_cold.names.clone()
	lsw_call('store-close', [h])
	for e in lsw_segments(ldir, prefix) {
		assert e in named, 'a segment the sidecar does not name outlives the close: ${e}'
	}
	h2 := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut got := 0
	for i in 0 .. 250 {
		k := lsw_call('store-get-alias', [h2, cx.mk_string('orders/${i}')])
		if k.is_scalar_node() && k.string_value() != '' {
			got++
		}
	}
	assert got == 250
	lsw_call('store-close', [h2])
}
