module code

import os

// fused_scratch_release_test.v — https://github.com/cx-home/cx-core-code/issues/270 slice 4e (H2O
// g4): a pass's paged scratch (fa_scratch) is unmapped off the query's thread. FaScratch.release
// hands its mappings to one process-wide releaser thread, which unmaps them and only then lowers
// g_fa_scratch_live; fa_scratch maps a new array only once nothing handed over is pending, so the
// peak does not rise. After a g4-shaped query at 1, 2 and 5 workers no mapping was unmapped on the
// releasing caller (g_fa_scratch_caller_unmaps), and once settled (fa_scratch_settle) none is
// left mapped; a second query straight after — the first one's mappings maybe still pending —
// answers the walker's bytes and maps nothing while a handed-over mapping is pending
// (g_fa_scratch_map_pending). g_fa_scratch_async_off (and CX_FUSED_SCRATCH_ASYNC=0): unmapped on
// the caller, as before, the same answer. The test's arrays are paged (g_fa_scratch_min lowered);
// off macOS nothing is paged and the counters stay as they were.

fn fsr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id4,v1,v2,v3'
	mut x := u64(4275)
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

fn fsr_program(path string) string {
	q := '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]'
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id4: [cast \$r.id4 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fsr_eval(prog string, walker bool) string {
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

fn test_a_query_s_paged_scratch_is_unmapped_off_its_thread_and_the_next_query_maps_after_it() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-scratch-release-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		fa_scratch_settle()
		g_fused_workers = 0
		g_fa_scratch_min = 0
		g_fa_scratch_async_off = false
	}
	path := os.join_path(dir, 'g4r.csv')
	os.write_file(path, fsr_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := fsr_program(path)
	g_fused_workers = 0
	walk := fsr_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	g_fa_scratch_min = 64 * 1024
	for workers in [1, 2, 5] {
		g_fused_workers = workers
		g_fa_scratch_async_off = false
		what := 'g4 on ${workers} workers'
		fa_scratch_settle()
		b_caller := g_fa_scratch_caller_unmaps
		b_maps := g_fa_scratch_maps
		b_handed := g_fa_scratch_handed
		b_pend := g_fa_scratch_map_pending
		b_agg := g_fused_agg_runs
		fused := fsr_eval(prog, false)
		assert g_fused_agg_runs > b_agg, '${what}: the aggregate kernels did not answer'
		assert fused == walk, '${what}: the answer differs from the walker\'s'
		$if macos {
			assert g_fa_scratch_maps > b_maps, '${what}: no array was paged scratch'
			if !fa_scratch_async_env_off {
				assert g_fa_scratch_caller_unmaps == b_caller, '${what}: ${g_fa_scratch_caller_unmaps - b_caller} mappings were unmapped on the releasing caller'
				assert g_fa_scratch_handed > b_handed, '${what}: no mapping was handed to the releaser'
			}
		}
		// straight after: the first query's mappings may still be pending
		b_caller2 := g_fa_scratch_caller_unmaps
		b_maps2 := g_fa_scratch_maps
		again := fsr_eval(prog, false)
		assert again == walk, '${what}, the second query: the answer differs from the walker\'s'
		assert g_fa_scratch_map_pending == b_pend, '${what}: ${g_fa_scratch_map_pending - b_pend} arrays were mapped while a released mapping was pending'
		$if macos {
			assert g_fa_scratch_maps > b_maps2, '${what}, the second query: no array was paged scratch'
			if !fa_scratch_async_env_off {
				assert g_fa_scratch_caller_unmaps == b_caller2, '${what}, the second query: ${g_fa_scratch_caller_unmaps - b_caller2} mappings were unmapped on the releasing caller'
			}
		}
		fa_scratch_settle()
		assert g_fa_scratch_pending == 0, '${what}: settled with ${g_fa_scratch_pending} mappings pending'
		assert g_fa_scratch_live == 0, '${what}: settled with ${g_fa_scratch_live} paged arrays left mapped'
		// the switch: unmapped on the caller, as before, the same answer
		g_fa_scratch_async_off = true
		b_caller3 := g_fa_scratch_caller_unmaps
		b_handed3 := g_fa_scratch_handed
		off := fsr_eval(prog, false)
		assert off == walk, '${what}, async off: the answer differs from the walker\'s'
		assert g_fa_scratch_handed == b_handed3, '${what}, async off: a mapping was handed to the releaser'
		assert g_fa_scratch_live == 0, '${what}, async off: ${g_fa_scratch_live} paged arrays left mapped'
		$if macos {
			assert g_fa_scratch_caller_unmaps > b_caller3, '${what}, async off: nothing was unmapped on the caller'
		}
	}
}

// https://github.com/cx-home/cx-core-code/issues/441: a table of scratch mappings keeps no
// address of a mapping after the mapping is released. The tables are heap blocks of
// (base, bytes) pairs — FaScratch.maps, the releaser's list, the statement arena's g_st_maps and
// g_st_free — and the blocks stay allocated (the collector's permanent generation holds them)
// after the munmap; the heap later carves objects at the released addresses, so a stale pair
// names an unrelated object. White-box: the test keeps a header of each block a table has had
// (the block it leaves when it grows too) and reads every slot of it, len or not, after the
// release. macOS alone maps (elsewhere fa_scratch answers the heap's array and no table fills).
fn fsr_stale(t []FaMap) int {
	mut n := 0
	if t.cap > 0 && !isnil(t.data) {
		p := unsafe { &FaMap(t.data) }
		for i in 0 .. t.cap {
			if !isnil(unsafe { p[i].base }) {
				n++
			}
		}
	}
	return n
}

fn fsr_fill(mut sc FaScratch, arrays int) [][]FaMap {
	mut held := [][]FaMap{}
	for _ in 0 .. arrays {
		a := fa_scratch[i64](mut sc, 16384)
		assert a.len == 16384
		if held.len == 0 || held[held.len - 1].data != sc.maps.data {
			held << unsafe { sc.maps }
		}
	}
	// the header read last sees the table's whole length
	held[held.len - 1] = unsafe { sc.maps }
	return held
}

fn test_a_released_mapping_s_address_is_in_no_table_of_fa_scratch() {
	$if !macos {
		return
	}
	defer {
		fa_scratch_settle()
		g_fa_scratch_min = 0
		g_fa_scratch_async_off = false
	}
	g_fa_scratch_min = 64 * 1024
	fa_scratch_settle()
	for async_off in [true, false] {
		if !async_off && fa_scratch_async_env_off {
			continue
		}
		what := if async_off { 'unmapped on the caller' } else { 'handed to the releaser' }
		g_fa_scratch_async_off = async_off
		mut sc := FaScratch{}
		held := fsr_fill(mut sc, 20)
		assert sc.maps.len == 20, '${what}: ${sc.maps.len} of 20 arrays were paged scratch'
		assert held.len > 1, '${what}: the table of 20 mappings never grew'
		assert fsr_stale(held[held.len - 1]) == 20
		// a block the table left when it grew: its pairs are the new block's now
		for i in 0 .. held.len - 1 {
			assert fsr_stale(held[i]) == 0, '${what}: the block the table left at ${held[i].cap} pairs still holds ${fsr_stale(held[i])} addresses'
		}
		sc.release()
		fa_scratch_settle()
		assert g_fa_scratch_live == 0, '${what}: ${g_fa_scratch_live} paged arrays left mapped'
		for i in 0 .. held.len {
			assert fsr_stale(held[i]) == 0, '${what}: after the release the table\'s block of ${held[i].cap} pairs still holds ${fsr_stale(held[i])} addresses of released mappings'
		}
		if !async_off {
			assert !isnil(g_fa_releaser)
			fa_releaser_mu.lock()
			left := fsr_stale(unsafe { g_fa_releaser.list })
			fa_releaser_mu.unlock()
			assert left == 0, 'the releaser\'s list still holds ${left} addresses of mappings it unmapped'
		}
	}
}

fn test_a_released_block_s_address_is_in_no_table_of_the_statement_arena() {
	$if !macos {
		return
	}
	keep0 := g_st_keep_off
	defer {
		g_st_keep_off = true
		st_release()
		st_drop_kept()
		g_st_keep_off = keep0
	}
	g_st_keep_off = true
	st_release()
	st_drop_kept()
	// every block mapped fresh and unmapped at the statement's end: three blocks of their own
	for _ in 0 .. 3 {
		assert !isnil(st_carve(st_block + 1))
	}
	t := unsafe { g_st_maps }
	assert fsr_stale(t) == 3
	st_release()
	assert fsr_stale(t) == 0, 'g_st_maps\' block still holds ${fsr_stale(t)} addresses after st_release unmapped them'
	// a kept block: taken from g_st_free by the next statement, unmapped at that one's end
	g_st_keep_off = false
	assert !isnil(st_carve(64))
	st_release()
	assert g_st_free.len == 1, 'the block was not kept (${g_st_free.len})'
	f := unsafe { g_st_free }
	assert !isnil(st_carve(64))
	assert g_st_free.len == 0, 'the kept block was not taken'
	assert fsr_stale(f) == 0, 'g_st_free\'s block still holds the address of the block a carve took from it'
	t2 := unsafe { g_st_maps }
	g_st_keep_off = true
	st_release()
	assert fsr_stale(t2) == 0, 'g_st_maps\' block still holds ${fsr_stale(t2)} addresses after the kept block was unmapped'
	// st_drop_kept: two kept blocks unmapped
	g_st_keep_off = false
	assert !isnil(st_carve(st_block - 64))
	assert !isnil(st_carve(st_block - 64))
	st_release()
	assert g_st_free.len == 2, 'two blocks were not kept (${g_st_free.len})'
	f2 := unsafe { g_st_free }
	st_drop_kept()
	assert fsr_stale(f2) == 0, 'g_st_free\'s block still holds ${fsr_stale(f2)} addresses after st_drop_kept unmapped them'
}
