module cx

// gc_store_barrier is the collector's write barrier for a pointer store into
// SLOT made by a C atomic (a compare-and-swap that publishes built entries, a
// chunk stored into a set store's chunk array). Codegen's per-store barrier
// never sees a C store, and the slot's holder may already be traced when it
// lands: what the interpreter holds at a vgc_set_permanent epoch (its start-up,
// a big load) is in the permanent generation, never traced again — only its
// dirty spans are re-scanned — and any object may be black in a concurrent
// mark. Unbarriered, the object stored was reachable from nothing the
// collector read and was swept while the slot still named it
// (cx-core-code#460: a chunked string set grown by set:add read its members
// from reused memory — signal 11 in mk_element_packed_at, malloc_noscan of a
// negative size). Call it before AND after the store, as cx-core-code's
// chan_parker_slot_barrier does: a dirty bit a cycle cleared between the two
// is set again once the store has landed. A no-op off the -gc e collector.
@[inline]
fn gc_store_barrier(slot voidptr) {
	$if vgc_concurrent ? {
		vgc_wb_store(slot)
	}
}
