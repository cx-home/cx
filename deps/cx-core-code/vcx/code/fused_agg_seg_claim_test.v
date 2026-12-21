module code

import os

// fused_agg_seg_claim_test.v — https://github.com/cx-home/cx-core-code/issues/270 slice 4c (H2O g4 at all cores): on
// the segment route the scan's workers claim chunks from one counter (no range dealt a worker), a
// chunk's float cells go to the chunk's own place in one buffer and its local groups' offsets to
// the chunk's row of one table; the fold's workers claim blocks of 4 groups and fold the 4 chains
// in one loop, chunk by chunk, each group's cells in row order. The answers are the walker's, byte
// for byte: g4's shape (an int key of 100 values, two int means and one float mean) and a float
// [$sum] whose group 1 holds ~100,000 cells (past RULING SUM-270 (a)'s 65,536-cell blocks), at 1,
// 2, 4 and 5 workers, with the chunks claimed in order and in reverse (g_fa_seg_claim_rev, a
// test's hook: a worker's chunks come high to low, so a group's first row is the least over the
// workers, not the first a worker met). g_fa_seg_claims counts the groupings that claimed; the
// pass allocates nothing in its chunk loop (g_fa_scan_pass_allocs). g_fa_seg_claim_off (and
// CX_FUSED_SEG_CLAIM=0): the ranges dealt as before, the same answer, no claim. Slice 4c-b (g4): a
// claimed chunk's cells go to the claiming worker's own buffer at its running offset, never to a
// buffer the workers share — g_fa_seg_claim_shared (cells laid into a shared buffer) stays 0. With
// CX_FUSED_SEG_CLAIM=0 in the environment nothing claims, so the claim counter's assert is skipped.

fn fsc_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id4,k2,v1,v2,v3'
	mut x := u64(4270)
	for _ in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		// one row in three is group 1: ~100,000 rows of 300,000; the other 99 groups ~2,000 each,
		// so a 4-group block of the fold holds chains of very different lengths
		id := if r[0] % 3 == 0 { u64(1) } else { r[0] % 100 + 1 }
		sb << '${id},${r[0] % 2},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn fsc_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id4: [cast \$r.id4 :int], k2: [cast \$r.k2 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fsc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_segment_route_claims_its_chunks_and_group_blocks_with_the_walkers_bytes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-seg-claim-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		g_fa_fsum_off = false
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_seg_off = false
		g_fa_seg_claim_off = false
		g_fa_seg_claim_rev = false
	}
	// the segment route on one worker too: one part sums a float column read only by [$sum] and
	// mean in its scan unless switched off (fused_agg_fsum_scan_test.v, https://github.com/cx-home/cx-core-code/issues/339 S5)
	g_fa_fsum_off = true
	path := os.join_path(dir, 'g4c.csv')
	os.write_file(path, fsc_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := [
		// g4: three means by an int key of 100 values (v1, v2 int; v3 float)
		'[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]',
		// a float [$sum] (and mean) by the same key: group 1's ~100,000 cells cross a block edge
		'[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [= \$w3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, n: \$count, s1: [\$sum \$group/v1], s3: [\$sum \$group/v3], m3: [\$math:mean \$group/w3]}]]',
	]
	for q in cases {
		prog := fsc_program(path, q)
		g_fused_workers = 0
		walk := fsc_eval(prog, true)
		assert !walk.starts_with('ERR '), walk.limit(200)
		for workers in [1, 2, 4, 5] {
			for rev in [false, true] {
				g_fused_workers = workers
				g_fa_seg_claim_off = false
				g_fa_seg_claim_rev = rev
				order := if rev { ', claimed in reverse' } else { '' }
				what := '${q.limit(50)} on ${workers} workers${order}'
				b_agg := g_fused_agg_runs
				b_seg := g_fa_seg_runs
				b_claim := g_fa_seg_claims
				b_alloc := g_fa_scan_pass_allocs
				b_shared := g_fa_seg_claim_shared
				fused := fsc_eval(prog, false)
				assert g_fused_agg_runs > b_agg, '${what}: the aggregate kernels did not answer'
				assert fused == walk, '${what}: the answer differs from the walker\'s'
				assert g_fa_seg_runs == b_seg + 1, '${what}: the segment route was not taken'
				if !fa_seg_claim_env_off {
					assert g_fa_seg_claims > b_claim, '${what}: the segment route claimed no chunk (g_fa_seg_claims ${g_fa_seg_claims - b_claim})'
				}
				assert g_fa_seg_claim_shared == b_shared, '${what}: ${g_fa_seg_claim_shared - b_shared} chunks laid their cells into a buffer the workers share'
				assert g_fa_scan_pass_allocs == b_alloc, '${what}: the pass allocated ${g_fa_scan_pass_allocs - b_alloc} arrays'
			}
			// the switch: the ranges dealt as before, the same answer, no claim
			g_fa_seg_claim_rev = false
			g_fa_seg_claim_off = true
			b_off := g_fa_seg_claims
			b_seg := g_fa_seg_runs
			off := fsc_eval(prog, false)
			assert off == walk, '${q.limit(50)} on ${workers} workers, claim off: the answer differs from the walker\'s'
			assert g_fa_seg_runs == b_seg + 1, '${q.limit(50)} on ${workers} workers, claim off: the segment route was not taken'
			assert g_fa_seg_claims == b_off, '${q.limit(50)} on ${workers} workers: g_fa_seg_claim_off claimed'
		}
	}
}
