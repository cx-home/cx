module code

import os

// fused_agg_seg_claim_pieces_test.v — https://github.com/cx-home/cx-core-code/issues/270 slice 4c-c (H2O g4 at
// all cores): a claiming worker's own buffer (slice 4c-b, pt.segbuf) is a LAZY paged scratch — its
// range reserved once and a piece of fa_scratch_piece bytes mapped only when the worker's running
// offset first enters it, checked once a claimed chunk. The workers then map about the list's
// cells / piece pieces in all (each worker's last piece partly used), not workers x the list's
// cells / piece: g_fa_scratch_pieces after a g4-shaped claim query at 2 and 5 workers is at most
// cells * 8 / piece + 2 * workers. g_fa_scratch_min is lowered so the test's list pages (it is
// then the piece's bytes too); it stays above a chunk's rows-group buffer (65,536 ints = 512 KiB),
// so that buffer is the heap's and the only paged array of the claim is the laid-out buffer. The
// answers are the walker's, byte for byte.

const fscp_rows = 600000

fn fscp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id4,v1,v2,v3'
	mut x := u64(4271)
	for _ in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		sb << '${r[0] % 100 + 1},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn fscp_eval(prog string, walker bool) string {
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

fn test_a_claiming_workers_buffer_maps_its_pieces_as_its_offset_enters_them() {
	$if !macos {
		// paged scratch is macOS's (fa_scratch: elsewhere the heap's)
		return
	}
	if fa_seg_claim_env_off {
		// nothing claims under CX_FUSED_SEG_CLAIM=0
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-seg-claim-pieces-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_scratch_min = 0
	}
	path := os.join_path(dir, 'g4p.csv')
	os.write_file(path, fscp_csv(fscp_rows)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// g4: three means by an int key of 100 values — v1, v2 int (summed, not laid out), v3 float
	// (laid out: one cell a row)
	q := '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]'
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id4: [cast \$r.id4 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
	g_fused_workers = 0
	walk := fscp_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	// 600 KiB: above the rows-group buffer's 512 KiB, below the laid-out buffer's 4.8 MB
	g_fa_scratch_min = 600 << 10
	page := 16384
	piece := (g_fa_scratch_min + page - 1) / page * page
	cells := fscp_rows * 1
	for workers in [2, 5] {
		g_fused_workers = workers
		bound := u64(cells * 8 / piece + 2 * workers)
		b_claim := g_fa_seg_claims
		b_seg := g_fa_seg_runs
		b_maps := g_fa_scratch_maps
		b_pieces := g_fa_scratch_pieces
		fused := fscp_eval(prog, false)
		what := 'g4 on ${workers} workers'
		assert fused == walk, '${what}: the answer differs from the walker\'s'
		assert g_fa_seg_runs == b_seg + 1, '${what}: the segment route was not taken'
		assert g_fa_seg_claims > b_claim, '${what}: the segment route claimed no chunk'
		assert g_fa_scratch_maps > b_maps, '${what}: no buffer was paged scratch'
		pieces := g_fa_scratch_pieces - b_pieces
		assert pieces <= bound, '${what}: the workers mapped ${pieces} pieces of ${piece} bytes for ${cells} cells (at most ${bound}: each worker maps the pieces its offset enters, not the whole list\'s)'
	}
}
