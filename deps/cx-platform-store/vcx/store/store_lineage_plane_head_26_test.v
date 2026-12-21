module store

// cx-platform-store#26 (batch put vs MongoDB, 0.981x at 10,000,000 rows on
// box-p with the bulk collector term): every columnar commit's lineage publish
// builds its stack (lin_stack_of), and the stack asked every sealed segment
// for its aliases-plane head — a filter probe and a search in the segment's
// mapped image, its pages ensured again — though a sealed segment never
// changes; the segment count grows with the store, so the publish did
// (LinCold_head + ColdImage_ensure / mmap under store_lineage_seal_publish,
// 2.3 % -> 6.1 % of a put-docs call from 1M to late 10M, box-p-swq1p). A
// segment answers its plane head from its image once.

fn lph_seg(from int, n int) &LinCold {
	mut acts := []StoreAdvance{}
	mut hd := map[string]i64{}
	for i in from .. from + n {
		acts << StoreAdvance{
			plane: 'aliases'
			kind:  'advance'
			name:  'orders/o-${i}'
			hash:  'h${i}'
			pos:   1
			ppos:  i64(i + 1)
		}
		hd[store_feed_stream_key('aliases', 'orders/o-${i}')] = i64(i + 1)
	}
	hd[store_alias_plane_key] = i64(from + n)
	return lin_cold_mem(lin_encode(LinActs{ tail: acts }, hd), 'lin-${from}') or { panic(err) }
}

fn test_a_stack_build_reads_each_sealed_segments_plane_head_once_26() {
	mut segs := []&LinCold{}
	mut names := []string{}
	mut sums := []string{}
	for s in 0 .. 8 {
		segs << lph_seg(s * 100, 100)
		names << 'lin-${s}'
		sums << '${s}'
	}
	defer {
		for mut sg in segs {
			sg.close()
		}
	}
	r0 := g_lin_plane_head_reads
	for _ in 0 .. 20 {
		st := lin_stack_of(segs, names, sums)
		assert st.nacts == 800
		assert st.head(store_alias_plane_key) == 800, 'the stack answers the plane head of its newest segment'
	}
	got := g_lin_plane_head_reads - r0
	assert got <= 8, '20 stack builds over 8 sealed segments read a segment plane head from its image ${got} times (once a segment is 8)'
}
