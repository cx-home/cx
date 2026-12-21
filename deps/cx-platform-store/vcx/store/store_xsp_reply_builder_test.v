module store

import cx

// cx-platform-store#55: the docs-put reply (one [d hash=…] per document of the batch) is built
// in one builder, not by `+=`. Each `+=` copied the whole reply so far into a fresh string, so
// reference#22's 10,000-document load batches allocated ~4 GB of transient strings apiece under
// the XSP server's lock — nearly all large allocations, each able to force a full collection of
// the daemon's 13-20 GB heap (vgc_alloc_large -> vgc_force_collect) while every other session
// waited past its 30 s budget. The meter is the collector's allocated-bytes count (gc_total_allocated; the
// test runs one thread): a reply of L bytes may allocate a small multiple of L, never the n^2/2 of the copies.

fn rb_hashes(n int) []cx.Node {
	mut hs := []cx.Node{cap: n}
	for i in 0 .. n {
		hs << cx.mk_string('sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4))
	}
	return hs
}

fn test_docs_put_reply_is_one_builder() {
	n := 4000
	hs := rb_hashes(n)
	before := gc_total_allocated()
	assert before > 0, 'the tests run under the collector (-gc e)'
	reply := sx_docs_put_reply(hs)
	allocated := gc_total_allocated() - before
	assert reply.starts_with('[docs-put-result [d hash="sha2-256:')
	assert reply.ends_with('"]]')
	assert reply.count('[d hash="') == n
	h0 := sw_scalar(hs[0])
	assert reply.contains(' [d hash="${h0}"]')
	assert allocated < u64(reply.len) * 8, 'a ${reply.len}-byte docs-put reply of ${n} hashes allocated ${allocated} bytes (more than 8x its length: a copy of the reply so far per hash)'
}

fn test_docs_put_reply_empty() {
	assert sx_docs_put_reply([]cx.Node{}) == '[docs-put-result]'
}
