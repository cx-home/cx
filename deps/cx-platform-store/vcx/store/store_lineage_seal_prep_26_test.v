module store

// cx-platform-store#26: a columnar put-docs commit seals the lineage after its
// Parquet part and its refs level (lineage seal 207, part write 229, refs
// encode + stack push 307 of the commit's 827 writer samples, w26 1M on
// box-p), one after the other. The seal's segment work (the new segment's
// image and file, the merges below it) reads only the lineage; only the
// sidecar names the refs stack. So the seal is two steps:
// store_lineage_seal_prep writes the segments and names nothing, and
// store_lineage_seal_publish replaces the sidecar, which is the seal's commit
// point. A prepared seal that is not published leaves the sealed lineage as it
// was (store_lineage_seal_drop lets its segments go), so the commit can run the
// prep beside its part and refs work and publish or drop it at its end.
import code { caps_set_all }
import cx
import os

fn lsp_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn lsp_ms(n cx.Node) &MemStore {
	ms, _, ok := store_get_open(n)
	assert ok
	return ms
}

fn lsp_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	lsp_call('store-put-docs', [h, store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])])
}

fn lsp_alias_count(h cx.Node, n int) int {
	mut got := 0
	for i in 0 .. n {
		k := lsp_call('store-get-alias', [h, cx.mk_string('orders/${i}')])
		if k.is_scalar_node() && k.string_value() != '' {
			got++
		}
	}
	return got
}

fn lsp_segments(dir string, prefix string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(prefix) && !e.contains('.tmp') {
			out << e
		}
	}
	out.sort()
	return out
}

fn test_a_prepared_seal_names_nothing_until_it_is_published() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_lin_sealprep_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms := lsp_ms(h)
	assert ms.lineage_active && ms.lineage_path != ''
	lsp_put(h, 0, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	ldir := os.dir(ms.lineage_path)
	prefix := store_lin_prefix(ms)
	names1 := ms.lin_cold.names.clone()
	assert names1.len > 0
	assert ms.advances.len == 0

	// prepared: the new segment is on disk, the sidecar and the store's
	// lineage are as they were
	// (the sidecar is also the acts' append log: it is read after the puts)
	lsp_put(h, 50, 50)
	acts := ms.advances.len
	assert acts > 0
	side1 := os.read_file(ms.lineage_path) or { panic(err) }
	p := store_lineage_seal_prep(mut ms, false)
	assert p.ok
	side1p := os.read_file(ms.lineage_path) or { panic(err) }
	assert side1p == side1, 'a prepared seal leaves the sidecar'
	assert ms.lin_cold.names == names1, 'a prepared seal leaves the sealed segments'
	assert ms.advances.len == acts, 'a prepared seal leaves the acts it holds staged'
	newest := p.names.last()
	assert newest !in names1
	assert os.exists(os.join_path(ldir, newest)), 'the prepared segment is on disk'

	// published: the sidecar names the prepared segments and the refs stack
	store_lineage_seal_publish(mut ms, p, ms.refs_crc, false)
	side2 := os.read_file(ms.lineage_path) or { panic(err) }
	assert side2 != side1
	assert side2.contains(newest)
	assert ms.lin_cold.names == p.names
	assert ms.advances.len == 0
	store_lineage_sweep_join(mut ms) // the publish's removals are a worker's (cx-platform-store#26)
	for e in lsp_segments(ldir, prefix) {
		assert e in p.names, 'a segment the sidecar does not name is gone at the publish: ${e}'
	}

	// dropped: the sealed lineage stays the published one, and the next seal
	// still seals every act
	lsp_put(h, 100, 50)
	side3 := os.read_file(ms.lineage_path) or { panic(err) }
	p2 := store_lineage_seal_prep(mut ms, false)
	assert p2.ok
	store_lineage_seal_drop(mut ms, p2)
	side3d := os.read_file(ms.lineage_path) or { panic(err) }
	assert side3d == side3, 'a dropped seal leaves the sidecar'
	for e in lsp_segments(ldir, prefix) {
		assert e in p.names, 'a dropped seal leaves none of its segment files: ${e}'
	}
	assert ms.lin_cold.names == p.names
	assert ms.advances.len > 0
	store_lineage_seal(mut ms, ms.refs_crc, false)
	assert ms.advances.len == 0
	lsp_call('store-close', [h])

	// the store reopens on the sealed lineage with every document named
	h2 := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	assert lsp_alias_count(h2, 150) == 150
	ms2 := lsp_ms(h2)
	assert ms2.lineage_active
	lsp_call('store-close', [h2])
}

// the seal as one step is the two steps: the same acts sealed, the same
// sidecar shape, at every seal of a run of batches
fn test_the_one_step_seal_is_prep_then_publish() {
	caps_set_all()
	mut sides := []string{}
	for mode in ['one', 'two'] {
		dir := os.join_path(os.temp_dir(), 'cx_lin_sealprep_${mode}_${os.getpid()}')
		os.rmdir_all(dir) or {}
		h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
		mut ms := lsp_ms(h)
		mut counts := []string{}
		for b in 0 .. 6 {
			lsp_put(h, b * 40, 40)
			if mode == 'one' {
				store_lineage_seal(mut ms, ms.refs_crc, false)
			} else {
				p := store_lineage_seal_prep(mut ms, false)
				assert p.ok
				store_lineage_seal_publish(mut ms, p, ms.refs_crc, false)
			}
			mut n := 0
			for s in ms.lin_cold.segs {
				n += s.nacts
			}
			counts << '${ms.lin_cold.names.len}:${n}'
		}
		sides << counts.join(',')
		lsp_call('store-close', [h])
		os.rmdir_all(dir) or {}
	}
	assert sides[0] == sides[1], 'segments:acts per seal — one step ${sides[0]}, two steps ${sides[1]}'
}
