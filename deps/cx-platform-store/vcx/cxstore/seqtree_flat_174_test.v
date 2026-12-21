module cxstore

// seqtree_flat_174_test.v — https://github.com/cx-home/cx-platform-store/issues/174: the flat
// child list store_element now collects builds the seq-tree build_seqtree builds over the same
// refs — the same seq-nodes, the same root — at every width around the fanout's edges, and the
// names put_owned_to appends are the names put_owned answers.

fn sft_refs(n int) [][]u8 {
	mut sink := ObjectSink{}
	mut out := [][]u8{}
	for i in 0 .. n {
		out << sink.put_owned('leaf ${i}'.bytes())
	}
	return out
}

fn test_build_seqtree_flat_matches_build_seqtree_174() {
	for fanout in [2, 3, 32] {
		for n in [0, 1, 2, 3, 31, 32, 33, 64, 1023, 1024, 1025, 3000] {
			refs := sft_refs(n)
			mut flat := []u8{}
			for r in refs {
				flat << r
			}
			mut a := ObjectSink{}
			mut b := ObjectSink{}
			ra := build_seqtree(mut a, refs, fanout)
			rb := build_seqtree_flat(mut b, flat, fanout)
			assert ra == rb, 'fanout ${fanout} n ${n}: root'
			assert a.hex_keys(0) == b.hex_keys(0), 'fanout ${fanout} n ${n}: the same seq-nodes in the same order'
			for i in 0 .. a.len() {
				assert b.payload_at(i) == a.payload_at(i)
			}
		}
	}
}

fn test_put_owned_to_appends_the_name_put_owned_answers_174() {
	mut a := ObjectSink{}
	mut b := ObjectSink{}
	mut out := []u8{}
	for i in 0 .. 40 {
		p := 'payload ${i % 30}'.bytes()
		h := a.put_owned(p)
		b.put_owned_to(p.clone(), mut out)
		assert out[out.len - 32..] == h
		b.put_to(p, mut out)
		assert out[out.len - 32..] == h
	}
	assert a.hex_keys(0) == b.hex_keys(0)
	assert b.len() == a.len()
}
