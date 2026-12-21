module cx

// new_attribute_alloc_test.v — cx-home/cx-core-data#103: an attribute with no
// namespace fields allocates nothing in new_attribute. The function heap-copied
// its 112 B AttributeMeta parameter on entry, every call — ~3.4 KB a served bus
// publish of cx-home/cx-core-code#399's "building elements" row.
fn test_new_attribute_without_namespace_allocates_nothing() {
	sv := sv_int(7)
	a0 := new_attribute('n', sv, AttributeMeta{ data_type: 'int' })
	assert a0.name == 'n'
	assert a0.meta == unsafe { nil }
	n := 1000
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut k := 0
	for _ in 0 .. n {
		a := new_attribute('n', sv, AttributeMeta{ data_type: 'int' })
		b := new_attribute('s', sv, AttributeMeta{})
		if a.meta == unsafe { nil } && b.meta == unsafe { nil } {
			k++
		}
	}
	after := gc_heap_usage().bytes_since_gc
	assert k == n
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / u64(2 * n)
	assert per == 0, 'new_attribute allocated ${per} B a call with no namespace fields'
}

// the namespace fields still land in the meta record
fn test_new_attribute_with_namespace_keeps_its_meta() {
	a := new_attribute('p:n', sv_int(1), AttributeMeta{ local: 'n', ns_uri: 'urn:x' })
	assert a.meta != unsafe { nil }
	assert a.meta.local == 'n'
	assert (a.meta.ns_uri or { '' }) == 'urn:x'
}
