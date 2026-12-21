module cx


// map_lazy.v — a LAZY map value (cx-core-code#272: cx pivots, TPC-H q09 and q12 at SF1).
//
// A map a fused pass builds from a list's columns ([?for-map [in $o $orders] [yield-map
// $o.o_orderkey $o.o_orderpriority]]) is often read only through the lookup table the pass makes of
// it beside (cx-core-code fused_map.v fm_lookup_of): a later kernel's [$map:get $prio $l.l_orderkey]
// never reads an entry. Building its 56 B entries and its index anyway was most of the pass —
// three tables of 1.5 M keys at SF1, where one answers every read the query makes.
//
// A lazy map holds its entry count and a SOURCE that answers the entries; its `es` carries the
// count and no data (as the keyed set store's does, map_grow.v), and its index is a MapIndexes
// whose `lazy` is set. The first read that needs an entry (MapNode.entries()) or a lookup
// (image_pos / kind_pos) asks the source once (two first readers at once each make an identical copy; the first published is kept), and keeps the entries and the index
// map_build_indexes builds of them; entries() publishes the entries into the node's `es` as the
// keyed store does. Every read answers what mk_map of the source's entries answers: the value is
// the same map, made later.
//
// The source must answer the same entries on every call, exactly `len` of them, with their keys
// distinct as mk_map's caller guarantees, and the node's flags (mk_lazy_map's `flags`) must be
// entries_flags of them.

// MapLazySource answers a lazy map's entries, in insertion order.
pub interface MapLazySource {
	lazy_entries() []MapEntry
}

// MapLazy is a lazy map's source and, once a read needed them, its entries and index (`made`, a
// &MapLazyMade published by compare-and-swap: no lock, so no target's threading is assumed).
@[heap]
pub struct MapLazy {
	src MapLazySource
	n   int
mut:
	made voidptr
}

// MapLazyMade is what the first read made of a lazy map's source.
@[heap]
struct MapLazyMade {
	es []MapEntry
	ix &MapIndexes = unsafe { nil }
}

// mk_lazy_map answers the map of the `len` entries `src` answers, its entries and index made on the
// first read that needs them. `flags` is entries_flags of those entries. Below the index threshold
// it is mk_map's own answer, made now.
pub fn mk_lazy_map(len int, flags u16, src MapLazySource) Node {
	if len < map_index_threshold {
		return mk_map(src.lazy_entries())
	}
	z := &MapLazy{
		src: src
		n:   len
	}
	m := MapNode{
		es:  unsafe {
			array{
				data:         nil
				len:          len
				cap:          len
				element_size: int(sizeof(MapEntry))
			}
		}
		idx: &MapIndexes{
			lazy: z
		}
	}
	return Node{
		nkind: .map_node
		flags: flags
		u:     NodePayload{
			p_map_node: &m
		}
	}
}

// map_is_lazy reports whether map `n` is a lazy map whose entries no read has needed yet (tests and
// the fused passes' own checks).
pub fn map_is_lazy(n Node) bool {
	if n.nkind != .map_node || n.flags & node_flag_shaped != 0 {
		return false
	}
	m := n.map_raw()
	return m.es.len > 0 && m.es.data == unsafe { nil } && !isnil(m.idx) && !isnil(m.idx.lazy)
}

// built answers what the lazy map's source made: the entries and their index. The first reader
// asks the source; two first readers at once each make an identical copy and the one published
// first is kept (as map_keyed_entries publishes); every later reader takes the kept one.
fn (z &MapLazy) built() &MapLazyMade {
	p := C.atomic_load_ptr(unsafe { &z.made })
	if p != unsafe { nil } {
		return unsafe { &MapLazyMade(p) }
	}
	es := z.src.lazy_entries()
	if es.len != z.n {
		panic('cx map_lazy.v: a lazy map\'s source answered ${es.len} entries for its ${z.n}')
	}
	mk := &MapLazyMade{
		es: es
		ix: map_build_indexes(es)
	}
	mut expected := unsafe { nil }
	gc_store_barrier(unsafe { &z.made })
	if C.atomic_compare_exchange_strong_ptr(unsafe { &z.made }, &expected, isize(voidptr(mk))) {
		gc_store_barrier(unsafe { &z.made })
		return mk
	}
	won := C.atomic_load_ptr(unsafe { &z.made })
	return unsafe { &MapLazyMade(won) }
}

// map_lazy_entries is MapNode.entries() for a lazy map: the entries the source answered, kept on
// the lazy map and published into the node's `es` (compare-and-swap of the data pointer, as
// map_keyed_entries publishes).
fn map_lazy_entries(m &MapNode, z &MapLazy) []MapEntry {
	b := z.built()
	mut expected := unsafe { nil }
	gc_store_barrier(unsafe { &m.es.data })
	if C.atomic_compare_exchange_strong_ptr(unsafe { &m.es.data }, &expected, isize(b.es.data)) {
		gc_store_barrier(unsafe { &m.es.data })
		return m.es
	}
	return b.es
}
