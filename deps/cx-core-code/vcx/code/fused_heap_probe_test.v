module code

// fused_heap_probe_test.v — cx-core-code#309 piece 141 (heap_probe; TPC-H q21, cx build
// --native): before a big unfilled array is mapped again in pieces (piece 138, fa_heap_pieces)
// its pages are asked of the system — a range the heap hands out again with its pages in core
// has nothing to fault and is left alone. That question was one mincore call over the whole
// range: every page of $lates' and $supps' eight arrays (66 MB) looked up on the main thread
// before the workers start — in 30 sampled cold runs of q21 (cell box-p-cea55, box-p arm64, V
// 5679b15117) 38 of the main thread's 336 samples in the query, all of fa_heap_pieces' 40 but 2.
// The answer wanted is one bit — are more than one in eight of its pages resident — and
// fa_heap_warm now reads it from fa_heap_probes pages spread evenly over the range, one page a
// call (a range of no more pages than that is read whole, as before). g_fa_heap_probed counts
// the pages asked; g_fa_heap_probe_off (CX_FUSED_HEAP_PROBE=0): the whole range, as before. No
// byte of an array depends on the answer: only an array nothing has written is handed here.

fn fhq_map(np usize) voidptr {
	base := unsafe { C.mmap(nil, np * 16384, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
	assert isize(base) != -1
	return base
}

fn test_a_big_ranges_pages_are_asked_by_a_spread_probe() {
	defer {
		g_fa_scratch_min = 0
		g_fa_heap_pieces_off = false
		g_fa_heap_probe_off = false
	}
	g_fa_scratch_min = 65536
	$if macos {
		page := usize(16384)
		np := usize(1024)
		for off in [false, true] {
			g_fa_heap_probe_off = off
			base := fhq_map(np)
			p := unsafe { &u8(base) }
			// 1,024 pages no write has touched: mapped in pieces, and with the probe on no more
			// than fa_heap_probes pages asked (off: every page)
			mut asked := g_fa_heap_probed
			mut made := g_fa_heap_pieces
			mut warm := g_fa_heap_pieces_warm
			fa_heap_pieces(base, np * page)
			assert g_fa_heap_pieces == made + 1 && g_fa_heap_pieces_warm == warm, 'off ${off}: an untouched range was not mapped in pieces'
			if off {
				assert g_fa_heap_probed - asked == u64(np), 'off ${off}: ${g_fa_heap_probed - asked} pages asked of ${np}'
			} else {
				assert g_fa_heap_probed - asked == u64(fa_heap_probes), 'off ${off}: ${g_fa_heap_probed - asked} pages asked, the probe is ${fa_heap_probes}'
			}
			// its first half written: more than one page in eight is resident — left as it is,
			// every byte kept
			unsafe {
				for k in 0 .. int(np) / 2 {
					p[usize(k) * page + 9] = u8(k % 251) + 1
				}
			}
			asked = g_fa_heap_probed
			made = g_fa_heap_pieces
			warm = g_fa_heap_pieces_warm
			fa_heap_pieces(base, np * page)
			assert g_fa_heap_pieces == made && g_fa_heap_pieces_warm == warm + 1, 'off ${off}: a half-resident range was mapped again'
			if !off {
				assert g_fa_heap_probed - asked == u64(fa_heap_probes)
			}
			mut bad := 0
			unsafe {
				for k in 0 .. int(np) / 2 {
					if p[usize(k) * page + 9] != u8(k % 251) + 1 {
						bad++
					}
				}
			}
			assert bad == 0, 'off ${off}: a half-resident range lost ${bad} bytes'
			// every page written: left as it is
			unsafe {
				for k in int(np) / 2 .. int(np) {
					p[usize(k) * page + 9] = 7
				}
			}
			warm = g_fa_heap_pieces_warm
			made = g_fa_heap_pieces
			fa_heap_pieces(base, np * page)
			assert g_fa_heap_pieces == made && g_fa_heap_pieces_warm == warm + 1, 'off ${off}: a resident range was mapped again'
			unsafe { C.munmap(base, np * page) }
		}
		// a range of no more pages than the probe is read whole on both arms
		g_fa_heap_probe_off = false
		small := usize(fa_heap_probes)
		base := fhq_map(small)
		asked := g_fa_heap_probed
		made := g_fa_heap_pieces
		fa_heap_pieces(base, small * page)
		assert g_fa_heap_pieces == made + 1, 'a small untouched range was not mapped in pieces'
		assert g_fa_heap_probed - asked == u64(small), '${g_fa_heap_probed - asked} pages asked of a range of ${small}'
		unsafe { C.munmap(base, small * page) }
	}
}
