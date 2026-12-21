module store

import cxstore

// cx-platform-store#60 (store-put11, 11-25): write-4's whole-server stalls are
// the server's GC cycles, and every put flushes: a one-document put with an
// alias spent ~2.0 KB of its 35 KB in store_graph_delta. Most of it was the
// bookkeeping of removals and re-sets that a put does not have: five maps (the
// removed-doc and removed-alias seen sets, the set aliases, the new erasures)
// built on every flush, each a fresh table, plus a list of lines grown from
// empty. A flush with no removal now costs the lines it writes and the delta's
// own lists, not empty tables.

fn gda_key(i int) string {
	mut d := []u8{len: 32}
	for k in 0 .. 32 {
		d[k] = u8((i * 131 + k * 17) & 0xff)
	}
	d[0] = u8(i & 0xff)
	d[1] = u8((i >> 8) & 0xff)
	return cxstore.address_of_digest(d, 0)
}

fn gda_root(i int) []u8 {
	mut r := []u8{len: 32}
	r[0] = u8(i & 0xff)
	r[1] = u8((i >> 8) & 0xff)
	r[2] = 7
	return r
}

// gda_put stands for a put of document i with alias 'w-<i>': what a put
// leaves for the next flush to write
fn gda_put(mut ms MemStore, i int) {
	h := gda_key(i)
	ms.doc_order << h
	ms.obj_roots[h] = gda_root(i)
	a := 'w-${i}'
	ms.aliases[a] = h
	ms.alias_order << a
	ms.alias_dirty << a
}

// gda_lines is what the flush of put i must write: its D record and its A
// record (the alias name's object named, as the delta names it)
fn gda_lines(ms &MemStore, i int) []string {
	h := gda_key(i)
	a := 'w-${i}'
	root := ms.obj_roots[h] or { panic('root') }
	nk := cxstore.object_name(a.bytes()).hex()
	return ['D\t${h}\t${root.hex()}', 'A\t${nk}\t${h}']
}

fn test_a_flush_of_a_put_costs_its_lines_not_the_bookkeeping_of_removals() {
	mut ms := MemStore{}
	// a store with history: 2,000 documents and aliases already manifested
	for i in 0 .. 2000 {
		gda_put(mut ms, i)
	}
	d0 := store_graph_delta(ms)
	assert d0.lines.len == 4000
	store_graph_delta_commit(mut ms, d0)
	k := 2000
	// what the lines alone cost: naming the alias and formatting both records
	l0 := gc_total_allocated()
	for j in 0 .. k {
		_ := gda_lines_cost(j)
	}
	l1 := gc_total_allocated()
	mut spent := u64(0)
	for j in 0 .. k {
		i := 2000 + j
		gda_put(mut ms, i)
		a0 := gc_total_allocated()
		d := store_graph_delta(ms)
		a1 := gc_total_allocated()
		spent += a1 - a0
		assert d.lines == gda_lines(ms, i)
		assert d.new_docs == [gda_key(i)] && d.removed_docs.len == 0
		assert d.set_aliases.len == 1 && d.removed_aliases.len == 0 && d.new_erased.len == 0
		store_graph_delta_commit(mut ms, d)
		assert ms.alias_manifested['w-${i}'] or { '' } == gda_key(i)
		assert ms.doc_manifested[gda_key(i)] or { false }
	}
	per := spent / u64(k)
	lines := (l1 - l0) / u64(k)
	// before: ~2.0 KB a flush on top of its lines; the delta's own lists (the
	// lines, the new key, the one set alias) fit in 768 B
	assert per <= lines + 768, 'store_graph_delta of a one-document put allocated ${per} B; its two lines alone cost ${lines} B'
}

// gda_lines_cost formats put i's two records from scratch (the key and root
// built as the delta reads them, outside the count)
fn gda_lines_cost(i int) []string {
	h := 'sha2-256:0000000000000000000000000000000000000000000000000000000000000000'
	a := 'w-${i}'
	nk := cxstore.object_name(a.bytes()).hex()
	return ['D\t${h}\t${h[9..]}', 'A\t${nk}\t${h}']
}
