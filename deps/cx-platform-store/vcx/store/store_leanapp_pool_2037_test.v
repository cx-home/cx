module store

// cx-private#2037 P22X W1 (design-private2037v 04:24): the node-hash scratch pool of step
// 2 (b) made its 64 scratches at first use and started each take at the next slot round
// the ring, so ONE writer used all 64 — each holding an 8 KiB shared block and its
// builder (W1's collector pool max +0.7 MB with CX_2037_LEANAPP=1; box-2 w1a: 64 of 64
// slots touched by one writer). With the cut a take starts at the lowest slot and a
// slot's scratch is made at its first take: one writer uses one, and the hashes stay
// the store's.
import cx
import sync.stdatomic

fn lpl_doc(i int) cx.Node {
	return (cx.parse('[entry seq="${i}" tenant="t" actor="w1" [put k="${i}" [v "${'x'.repeat(200)}"]]]') or {
		panic('parse')
	}).elements[0]
}

fn lpl_used() int {
	mut used := 0
	for s in g_lap_nh {
		if s.sc != unsafe { nil } && s.sc.blocks > 0 {
			used++
		}
	}
	return used
}

fn test_one_writer_uses_one_pooled_scratch_2037() {
	g_2037_leanapp = 1
	defer {
		g_2037_leanapp = 0
	}
	n := 400
	for i in 0 .. n {
		d := lpl_doc(i)
		h := lap_node_hash(d) or { panic('lap hash') }
		want := store_node_hash(d) or { panic('hash') }
		assert h == want, 'doc ${i}: the pooled hash ${h} is not the store\'s ${want}'
	}
	assert stdatomic.load_u64(&g_lap_nh_ready) == 1, 'the pool was never made'
	used := lpl_used()
	println('P22X pool: one writer, ${n} hashes, ${used} of ${g_lap_nh.len} scratches used')
	assert used <= 1, 'one writer used ${used} pooled scratches (bar 1)'
}
