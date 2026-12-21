module code

// map_put_member_bytes_test.v — https://github.com/cx-home/cx-core-code/issues/461:
// a fold of 12,000 `[$map:put $m k v]` of short string keys to 73-byte string
// values (cx-platform-connector#75's run index: identity -> sha2-256 address).
// The keys and values are built before the fold, so every byte the fold keeps
// or allocates is the map's (and the put's own working bytes).
//
// The contiguous grown buffer held 1.5x its entries (56 B each) and copied the
// whole buffer at each growth, old and new live at once: 100 B a member live
// after the fold, 490 B a member allocated by it (box-p, core e3bc5f7d2 + data
// a5ed6af). A wide one-kind map now moves into the valued chunked store
// (cx-core-data map_chunk_store.v ValChunk) at its first full copy past 4,096
// entries: 68 B a member live, 315 B allocated.
//   a — the bytes a member: live after the fold (and the largest live read
//       after a collection every 400 puts) at most 80 B, allocated by the fold
//       at most 400 B
//   b — the answers: every key reads its own value, map:keys answers the keys
//       in insertion order, an absent key is absent, a present put replaces
import cx

const mpm_n = 12000

fn mpm_inputs(n int) ([]cx.Node, []cx.Node) {
	mut ks := []cx.Node{cap: n}
	mut vs := []cx.Node{cap: n}
	for i in 0 .. n {
		ks << cx.mk_string('o-${i:05}')
		h := '${u64(i) * 0x9e3779b97f4a7c15:016x}'
		vs << cx.mk_string('sha2-256:' + h + h + h + h)
	}
	return ks, vs
}

fn mpm_fold(ks []cx.Node, vs []cx.Node) cx.Node {
	mut m := cx.mk_empty_map()
	for i in 0 .. ks.len {
		m = map_native_put([m, ks[i], vs[i]])
	}
	return m
}

// mpm_live — the bytes the collector counts live (vgc heap_live: marked at
// the last collection plus allocated since; read right after gc_collect)
fn mpm_live() i64 {
	return i64(gc_heap_usage().total_bytes)
}

fn test_a_the_bytes_a_member() {
	ks, vs := mpm_inputs(mpm_n)
	assert vs[0].string_value().len == 73, 'a: a value is 73 bytes'
	n := i64(mpm_n)
	// warm the heap with one fold of the same size
	_ := mpm_fold(ks, vs)
	gc_collect()
	gc_collect()
	l0 := mpm_live()
	h0 := i64(gc_heap_usage().heap_size)
	t0 := gc_total_allocated()
	mut m := cx.mk_empty_map()
	for i in 0 .. mpm_n {
		m = map_native_put([m, ks[i], vs[i]])
	}
	t1 := gc_total_allocated()
	h1 := i64(gc_heap_usage().heap_size)
	gc_collect()
	live := (mpm_live() - l0) / n
	alloc := i64(t1 - t0) / n
	// the largest live read between puts, a collection every 400 puts
	gc_collect()
	p0 := mpm_live()
	mut m2 := cx.mk_empty_map()
	mut peak := i64(0)
	for i in 0 .. mpm_n {
		m2 = map_native_put([m2, ks[i], vs[i]])
		if i % 400 == 399 {
			gc_collect()
			l := mpm_live() - p0
			if l > peak {
				peak = l
			}
		}
	}
	peak /= n
	println('461: ${mpm_n} members: live ${live} B a member, peak live ${peak}, allocated ${alloc}, heap grown ${(h1 - h0) / n} (bars: live and peak 80, allocated 400)')
	assert render_canonical(map_native_size([m])) == '${mpm_n}'
	assert render_canonical(map_native_size([m2])) == '${mpm_n}'
	assert live <= 80, 'a: the folded map keeps ${live} B a member live (bar 80): a contiguous buffer holds 1.5x its entries'
	assert peak <= 80, 'a: the fold holds ${peak} B a member live at its largest (bar 80)'
	assert alloc <= 400, 'a: the fold allocates ${alloc} B a member (bar 400): a contiguous buffer copies itself at each growth'
}

fn test_b_the_folded_map_answers_as_before() {
	ks, vs := mpm_inputs(mpm_n)
	m := mpm_fold(ks, vs)
	assert render_canonical(map_native_size([m])) == '${mpm_n}', 'b: size'
	for i in 0 .. mpm_n {
		assert map_native_get([m, ks[i]]).string_value() == vs[i].string_value(), 'b: get ${i}'
	}
	assert render_canonical(map_native_contains([m, cx.mk_string('o-99999')])) == 'false', 'b: absent'
	keys := map_native_keys([m])
	kseq := keys.element().items
	assert kseq.len == mpm_n, 'b: keys count'
	for i in [0, 1, 4095, 4096, 8192, 11999] {
		assert kseq[i].string_value() == 'o-${i:05}', 'b: key ${i} out of order'
	}
	again := map_native_put([m, ks[7], cx.mk_string('x')])
	assert render_canonical(map_native_size([again])) == '${mpm_n}', 'b: a present put grew the map'
	assert map_native_get([again, ks[7]]).string_value() == 'x', 'b: a present put did not replace'
	assert map_native_get([m, ks[7]]).string_value() == vs[7].string_value(), 'b: the source changed'
	more := map_native_put([m, cx.mk_string('o-12000'), cx.mk_string('y')])
	assert map_native_get([more, cx.mk_string('o-12000')]).string_value() == 'y', 'b: an append after 12,000'
	assert render_canonical(map_native_size([m])) == '${mpm_n}', 'b: the append grew the source'
}
