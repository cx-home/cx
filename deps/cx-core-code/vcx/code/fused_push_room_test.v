module code

import os

// fused_push_room_test.v — https://github.com/cx-home/cx-core-code/issues/339 S2-fix (piece P1 again; H2O g1 / g2
// at all cores). S2 wrote a new group's cells in place, in room fa_open_room made once a chunk for every
// group the chunk's rows could open — a chunk's rows of first / count / sum / max / min / cell-count room
// in every part. A few-group key at all cores paid that room in each of its parts (g1: 100 groups, 28
// parts; box-2 3.71 ms on vs 2.24 with CX_FA_PUSH=0). Now the room follows the groups opened: a part's
// group arrays grow, all at once and by doubling (first room 64 groups), when a new group finds them
// full. g_fa_push_room counts the groups of room made: at most twice the groups opened (each part here
// opens all 100 of its key's groups), not a chunk's rows a part. And S3's table reserve: a part read the
// rate its first fa_size_probe rows opened groups at and reserved for its rows left as if it were the
// pass's only part (a hashed key: a pair past fa_pack_span here). Now only the pass's one part reserves
// (g10's one-core route keeps it: g_fa_scan_sized > 0 on 1 worker, 0 on 4). And (c): S3's wide slots only on
// the hashed route — g2's pair of 10,000 codes takes the pack route (a slot per code), whose tables (a
// part's and the merge's) keep the narrow slots they have with CX_FA_PROBE=0 (g_fa_probe_wide 0 there). Answers: the walker's, push on and off.

fn fpr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	// p: a pad no query reads, so a row is about H2O G1's width (~75 bytes) and the load's first piece
	// (fused_load_first_piece, 256 KB) holds ~3,400 rows — g2's first chunk opens ~2,900 of its 10,000
	// groups, under fa_part_min_groups, as the G1 file's does: all cores take the segment route
	// (fa_scan parts + fa_range_groups' merge), not the partition route a 30-byte row sent it to
	sb << 'a,b,s,k,v1,v3,p'
	pad := 'p'.repeat(44)
	mut x := u64(339301)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// a, b: 100 texts each (g1's id1; g2's id1 x id2); s: 1,000 ints; k: 100 ints; v1 an int, v3 a float
		sb << 'id${r % 100 + 1:03},id${(r >> 23) % 100 + 1:03},${(r >> 13) % 1000 + 1},${(r >> 7) % 100 + 1},${(r >> 20) % 5 + 1},${(r >> 11) % 100000}.25,${pad}'
	}
	return sb.join('\n') + '\n'
}

fn fpr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_few_group_key_makes_room_for_its_groups_not_its_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-room-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_push_off = false
	}
	p := os.join_path(dir, 'g.csv')
	os.write_file(p, fpr_csv(1000000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$d [?for [in \$r \$r0] [yield {a: \$r.a, b: \$r.b, s: [cast \$r.s :int], k: [cast \$r.k :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n"
	cases := {
		// g1's shape: one text key of 100 values, an int sum
		'text': '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.a] [yield {a: \$key, v1: [\$sum \$group/v1]}]]]'
		// one int key of 100 values, an int and a float sum
		// a pair past fa_pack_span (100 x 1,000 codes: the hashed route S3 sizes), 100,000 groups
		'pair': '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by (\$r.a, \$r.s)] [yield {a: [\$nth \$key 1], s: [\$nth \$key 2], v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}]]]'
		// g2's shape: a pair of two 100-value texts, 10,000 codes <= fa_pack_span (the pack route)
		'g2':   '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [group-by (\$r.a, \$r.b)] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], v1: [\$sum \$group/v1]}]]]'
		'int':  '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.k] [yield {k: \$key, v1: [\$sum \$group/v1], v3: [\$sum \$group/v3]}]]]'
	}
	mut seen := 0
	mut seen4 := 0
	mut pair4 := 0
	mut g2seen := 0
	for name, q in cases {
		prog := head + '      [= \$x ' + q + ']\n  ([\$count \$x], [\$nth \$x 1], [\$nth \$x [\$count \$x]], [?reduce \$x [using [?fn (\$acc \$row) [+ \$acc [?reduce [?for [in \$c [\$map:values \$row]] [yield [?if [= [\$kind-of \$c] :string] [then 1.0e0] [else [cast \$c :float]]]]] [using [?fn (\$b \$c) [+ \$b \$c]]] [init 0.0e0]]]]] [init 0.0e0]])]'
		walk := fpr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		for off in [false, true] {
			g_fa_push_off = off
			for workers in [1, 4] {
				g_fused_workers = workers
				ptr0 := g_fa_push_ptr
				room0 := g_fa_push_room
				sized0 := g_fa_scan_sized
				wide0 := g_fa_probe_wide
				packr0 := g_fa_pack_index_runs
				fused := fpr_eval(prog, false)
				assert walk == fused, '${name} on ${workers} (push off ${off}): the fused answer ${fused.limit(300)} differs from the walker\'s ${walk.limit(300)}'
				ptr := g_fa_push_ptr - ptr0
				room := g_fa_push_room - room0
				sized := g_fa_scan_sized - sized0
				wide := g_fa_probe_wide - wide0
				packr := g_fa_pack_index_runs - packr0
				if name == 'g2' {
					// (c): the pack route keeps narrow tables — a part's and the merge's
					println('fused_push_room g2 on ${workers} (push off ${off}): ${wide} wide tables, ${packr} pack-route merges')
					assert packr > 0, 'g2 on ${workers}: not the pack route (${packr} pack-route merges)'
					assert wide == 0, 'g2 on ${workers} (push off ${off}): ${wide} wide tables on the pack route'
					g2seen++
				}
				if name == 'pair' && workers == 1 {
					// the hashed route keeps its wide table (g10's one-core route)
					assert wide > 0, 'pair on 1 worker (push off ${off}): no wide table on the hashed route'
				}
				if name == 'pair' {
					println('fused_push_room pair on ${workers} (push off ${off}): ${sized} scans sized')
					if workers == 1 {
						// the pass's one part keeps S3's table reserved from its first rows (g10's one-core route)
						assert sized > 0, 'pair on 1 worker (push off ${off}): the one part\'s table was not sized from its first rows'
					} else {
						// more than one part: no part reserves for the key as if it were the pass's only part
						assert sized == 0, 'pair on ${workers} (push off ${off}): ${sized} parts reserved their table from their first rows'
						pair4++
					}
				}
				if off {
					assert ptr == 0 && room == 0, '${name} on ${workers} (push off): ptr ${ptr} room ${room}'
					continue
				}
				if ptr == 0 {
					// this shape took a route that opens no group in fa_scan at this worker count
					continue
				}
				seen++
				if workers > 1 {
					seen4++
				}
				println('fused_push_room ${name} on ${workers}: ${ptr} groups opened, ${room} groups of room')
				// room follows the groups opened: at most twice them (a part opens all 100 here)
				assert room <= 2 * ptr, '${name} on ${workers}: ${room} groups of room made for ${ptr} groups opened'
			}
		}
	}
	assert seen > 0, 'no case opened a group in fa_scan with push on'
	// g1's case: a few-group key at more than one worker
	assert seen4 > 0, 'no case opened a group in fa_scan with push on at 4 workers'
	assert pair4 > 0
	assert g2seen > 0
}
