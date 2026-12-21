module store

import cxstore
import os

// cx-platform-store#60 (store-put12, 11-25): every put flushes, and a put's
// flush named its alias twice. store_graph_delta hashes the alias name for
// its A record (object_name + hex), then the flush stages the name object
// through put_object, which hashes the same bytes again and hex-encodes the
// digest again (~0.45 KB of the ~34 KB a put leaves for the GC). The flush
// stages the name under the digest the delta already computed.

fn ssn_key(i int) string {
	mut d := []u8{len: 32}
	for k in 0 .. 32 {
		d[k] = u8((i * 131 + k * 17) & 0xff)
	}
	d[0] = u8(i & 0xff)
	d[1] = u8((i >> 8) & 0xff)
	return cxstore.address_of_digest(d, 0)
}

fn ssn_put(mut ms MemStore, i int) {
	h := ssn_key(i)
	ms.doc_order << h
	mut r := []u8{len: 32}
	r[0] = u8(i & 0xff)
	r[1] = u8((i >> 8) & 0xff)
	ms.obj_roots[h] = r
	a := 'w-${i}'
	ms.aliases[a] = h
	ms.alias_order << a
	ms.alias_dirty << a
}

fn test_a_flush_stages_its_alias_name_under_the_name_its_delta_computed() {
	dir := os.join_path(os.vtmp_dir(), 'cx_ssn60_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut ms := MemStore{
		root: dir
	}
	store_cxpack_backend(mut ms) or { panic(err) }
	for i in 0 .. 2000 {
		ssn_put(mut ms, i)
	}
	d0 := store_graph_delta(ms)
	store_cxpack_stage_delta_names(mut ms, d0) or { panic(err) }
	store_graph_delta_commit(mut ms, d0)
	k := 2000
	// what naming one alias costs: the sha256 and the hex of its digest
	n0 := gc_total_allocated()
	for j in 0 .. k {
		a := 'w-${2000 + j}'
		_ := cxstore.object_name(a.bytes()).hex()
	}
	n1 := gc_total_allocated()
	name := (n1 - n0) / u64(k)
	mut staged := u64(0)
	for j in 0 .. k {
		i := 2000 + j
		ssn_put(mut ms, i)
		d := store_graph_delta(ms)
		assert d.set_aliases == ['w-${i}']
		a0 := gc_total_allocated()
		store_cxpack_stage_delta_names(mut ms, d) or { panic(err) }
		a1 := gc_total_allocated()
		staged += a1 - a0
		// the name object is staged under the name the A record carries
		nm := cxstore.object_name('w-${i}'.bytes())
		assert d.lines[1] == 'A\t${nm.hex()}\t${ssn_key(i)}'
		got := ms.obj_pack.get_object(nm) or { panic('alias name w-${i} not staged') }
		assert got.bytestr() == 'w-${i}'
		store_graph_delta_commit(mut ms, d)
	}
	per := staged / u64(k)
	println('stage of one alias name: ${per} B; naming it costs ${name} B')
	// before: the stage named it again (sha256 + hex) on top of the copy and
	// the pending entry. Since cut 11 (object_name on the stack) naming costs
	// ~147 B and no longer dwarfs the stage, so the bound is the stage's own:
	// 316 B (the name's copy + the pending entry, box-d3 11-25); naming
	// again would add >= 97 B (the digest and its hex)
	assert per <= 340, 'staging a put\'s alias name allocated ${per} B (naming it costs ${name} B): the stage hashed it again'
}
