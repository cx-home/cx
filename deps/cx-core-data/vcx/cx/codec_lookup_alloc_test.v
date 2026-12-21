module cx

// codec_lookup_alloc_test.v — cx-home/cx-core-code#209: a codec lookup reads
// the registry in place and allocates nothing. Each lookup of a base-table
// codec missed the runtime overlay first, and the missed index read built a
// heap error value that the generated code freed again at once — an
// allocation and an explicit free per lookup, on every converting thread
// (the seven-thread idem_records hammer's crash frame was that free).
fn test_codec_lookup_allocates_nothing() {
	names := ['cx', 'json', 'xml', 'yaml', 'csv']
	for n in names {
		c := codec_lookup(n) or { panic('codec ${n} is not registered') }
		assert c.name == n
	}
	if _ := codec_lookup('no-such-codec') {
		assert false, 'an unknown codec answered'
	}
	// what the loop allocates, read as bytes allocated since the last
	// collection (a free does not lower it) with no collection in between
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut found := 0
	for _ in 0 .. 20000 {
		for n in names {
			if _ := codec_lookup(n) {
				found++
			}
		}
		if _ := codec_lookup('no-such-codec') {
			found--
		}
	}
	after := gc_heap_usage().bytes_since_gc
	assert found == 20000 * names.len
	// 120,000 lookups; a 32-byte error per overlay miss was ~3.8 MB
	assert gc_cycles() == c0, 'codec lookups allocated enough to run a collection'
	assert after - before < 64 * 1024, 'codec lookups allocated ${after - before} bytes'
}

// The hammer's shape (cx-home/cx-core-code#209: seven threads, 1000 rounds
// each, the idem_records round whose crash frame was codec_lookup's free):
// every thread looks up every base-table codec and one unknown name on every
// round, each lookup answers the codec it names.
fn lookup_rounds(rounds int) int {
	names := ['cx', 'json', 'xml', 'yaml', 'csv']
	mut found := 0
	for _ in 0 .. rounds {
		for n in names {
			c := codec_lookup(n) or { continue }
			if c.name == n {
				found++
			}
		}
		if _ := codec_lookup('no-such-codec') {
			found--
		}
	}
	return found
}

fn test_codec_lookup_seven_threads() {
	mut ts := []thread int{}
	for _ in 0 .. 7 {
		ts << spawn lookup_rounds(1000)
	}
	counts := ts.wait()
	for c in counts {
		assert c == 1000 * 5
	}
}
