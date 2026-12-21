module code

import os

// fused_heap_pieces_test.v — cx-core-code#309 piece 138 (heap_pieces; TPC-H q21's $lates and
// $supps, cx build --native): a grouping's answer arrays — each group's first row, rows, key and
// folded int, 1.4 million slots each — are heap arrays that are not zero-filled (fa_unfilled) and
// are written for the first time by the workers, a range of groups each. The first write of a
// page is a fault, and the faults of one mapping are served one at a time (fa_scratch's
// measurement: 16 workers first writing one 80 MB heap array took 9-11 ms, the same range mapped
// in pieces 2 ms): in 30 sampled cold runs of q21 (cell box-p-cea54, box-p arm64) the workers'
// copy of $lates' groups into those arrays read 622 samples and $supps' fill 531, of ~3,200 in
// the query's kernels. A big unfilled array whose pages are not yet resident now has the whole
// hardware pages inside it mapped again in pieces (fa_heap_pieces: fresh zero pages over the
// span's own — the collector's own decommit does the same), so the workers' first writes are
// served side by side. g_fa_heap_pieces counts the arrays mapped so, g_fa_heap_pieces_warm those
// left as they were because their pages are resident (a span the heap handed out again: nothing
// to fault); g_fa_heap_pieces_off (CX_FUSED_HEAP_PIECES=0): no array is touched, as before. The
// array's slots are the heap's — it is kept, grown and collected as any other; no answer changes.

fn fhp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// lt.csv, 300,000 rows (five chunks): `ok` in order from 1, runs of 1 to 4 rows (~120,000
// groups: a megabyte of keys); `sk` 0 .. 399; `rd` / `cd` 0 .. 29.
fn fhp_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,rd,cd'
	mut x := u64(309138)
	mut key := i64(1)
	mut left := 2
	for _ in 0 .. 300000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = int(r[1] % 4) + 1
		}
		left--
		sb << '${key},${r[2] % 400},${r[0] % 30},${r[1] % 30}'
	}
	p := os.join_path(dir, 'lt.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fhp_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

// a big unfilled array is the heap's array with every slot its own: written and read back whole
fn test_a_big_unfilled_array_is_mapped_in_pieces_and_holds_what_is_written() {
	defer {
		g_fa_scratch_min = 0
		g_fa_heap_pieces_off = false
	}
	g_fa_scratch_min = 65536
	for off in [false, true] {
		g_fa_heap_pieces_off = off
		before := g_fa_heap_pieces
		warm := g_fa_heap_pieces_warm
		n := 3_000_000
		mut a := fa_unfilled[i64](n)
		assert a.len == n
		for i in 0 .. n {
			a[i] = i64(i) * 7 - 3
		}
		mut bad := 0
		for i in 0 .. n {
			if a[i] != i64(i) * 7 - 3 {
				bad++
			}
		}
		assert bad == 0, 'off ${off}: ${bad} slots of a big unfilled array lost their value'
		// it grows as any heap array
		a << i64(-1)
		assert a.len == n + 1 && a[n] == -1 && a[n - 1] == i64(n - 1) * 7 - 3
		if off {
			assert g_fa_heap_pieces == before && g_fa_heap_pieces_warm == warm, 'the switch off: an array was mapped again'
		} else {
			$if macos {
				assert g_fa_heap_pieces + g_fa_heap_pieces_warm > before + warm, 'a big unfilled array was neither mapped in pieces nor found resident'
			}
		}
		// a small one is left alone
		b0 := g_fa_heap_pieces + g_fa_heap_pieces_warm
		mut s := fa_unfilled[int](1000)
		s[999] = 5
		assert g_fa_heap_pieces + g_fa_heap_pieces_warm == b0
	}
}

// only the whole hardware pages inside the range are mapped again: what lies before and after it
// in its first and last page keeps its bytes; a range whose pages are resident keeps them all
fn test_the_pages_around_the_range_and_a_resident_range_keep_their_bytes() {
	defer {
		g_fa_scratch_min = 0
		g_fa_heap_pieces_off = false
	}
	g_fa_scratch_min = 65536
	$if macos {
		page := usize(16384)
		np := usize(64)
		base := unsafe { C.mmap(nil, np * page, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
		assert isize(base) != -1
		p := unsafe { &u8(base) }
		// the first and the last page written whole; the 62 between them never touched
		unsafe {
			vmemset(p, 0x5a, int(page))
			vmemset(p + (np - 1) * page, 0xa5, int(page))
		}
		before := g_fa_heap_pieces
		// the range: from 100 bytes before the second page to 100 bytes into the last
		unsafe { fa_heap_pieces(voidptr(p + page - 100), 62 * page + 200) }
		assert g_fa_heap_pieces == before + 1, 'a range of 62 untouched pages was not mapped in pieces'
		mut bad := 0
		unsafe {
			for i in 0 .. int(page) {
				if p[i] != 0x5a || p[int((np - 1) * page) + i] != 0xa5 {
					bad++
				}
			}
			// the pages between read zero and take a write
			for k in 1 .. int(np) - 1 {
				if p[usize(k) * page] != 0 || p[usize(k) * page + page - 1] != 0 {
					bad++
				}
				p[usize(k) * page + 7] = u8(k)
			}
			for k in 1 .. int(np) - 1 {
				if p[usize(k) * page + 7] != u8(k) {
					bad++
				}
			}
		}
		assert bad == 0, '${bad} bytes around or inside the range are not what was written'
		// every page now resident: the same range is left as it is
		warm := g_fa_heap_pieces_warm
		b2 := g_fa_heap_pieces
		unsafe { fa_heap_pieces(voidptr(p + page - 100), 62 * page + 200) }
		assert g_fa_heap_pieces == b2 && g_fa_heap_pieces_warm == warm + 1, 'a resident range was mapped again'
		unsafe {
			for k in 1 .. int(np) - 1 {
				if p[usize(k) * page + 7] != u8(k) {
					bad++
				}
			}
		}
		assert bad == 0, 'a resident range lost ${bad} bytes'
		unsafe { C.munmap(base, np * page) }
	}
}

fn test_groupings_answer_the_walkers_with_their_arrays_mapped_in_pieces() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-heap-pieces-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_heap_pieces_off = false
		g_fa_scratch_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	h := fhp_head(fhp_csv(dir))
	tail := '  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 1], [\$map:get \$m 2], [\$map:get \$m 77777])]\n'
	cases := {
		// q21's $lates: [where]s before a group-by of an int key in order, one distinct count
		'lates': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			tail
		// q21's $supps: no [where]
		'supps': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			tail
		// the groups' rows counted and summed, as records
		'recs':  h +
			'  [?to-array [?for [in \$l \$li] [where [> \$l.rd 3]] [= \$s \$l.sk] [group-by \$l.ok] [limit 50] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], c: \$count, t: [\$sum \$group/s]}]]]]\n'
	}
	g_fa_scratch_min = 65536
	for name, prog in cases {
		want := fhp_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_heap_pieces_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fa_heap_pieces
				warm := g_fa_heap_pieces_warm
				got := fhp_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if off {
					assert g_fa_heap_pieces == before && g_fa_heap_pieces_warm == warm, '${name} workers ${w}: the switch off, an array was mapped again'
				}
			}
		}
	}
	// with the switch on the passes above met big unfilled arrays (macOS: mapped in pieces, or
	// found resident)
	$if macos {
		assert g_fa_heap_pieces + g_fa_heap_pieces_warm > 0
	}
}
