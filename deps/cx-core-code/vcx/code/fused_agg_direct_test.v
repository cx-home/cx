module code

import os
import cx

// fused_agg_direct_test.v — https://github.com/cx-home/cx-core-code/issues/339 S4 (piece P2 fa-g5-direct;
// H2O g5 and g8 by id6: 100,000 int values over 10 M rows). A one-part int key's slot map spans at
// most max(65,536, rows / 16) values of the scan, capped at 2^21 (fa_direct_span) — not 65,536 — so
// such a key finds a row's group at its value less its chunks' least bound (the direct route of
// slice 4a), not by hash. The rows / 16 rule is read on a small list with the floor lowered
// (g_fa_direct_floor): a key of 3,000 values over 60,000 rows (rows / 16 = 3,750) goes direct and
// is counted (g_fa_direct_wide); a key of 5,000 values over the same rows does not. The answers
// (g5's shape: sums of two int columns and a float column, and a mean, by the key) are the
// walker's, byte for byte, on 1, 2 and 4 workers, and the same with CX_FA_DIRECT off
// (g_fa_direct_off: the span limit of before).

fn fd_csv(rows int, span u64) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id6,v1,v2,v3'
	mut x := u64(339004)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		// the first rows hold the least and the greatest value, so the span is exactly `span`
		id := if i == 0 { u64(1) } else if i == 1 { span } else { r[0] % span + 1 }
		sb << '${id},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn fd_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fd_eval(prog string, walker bool) string {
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

const fd_query = '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3], m3: [\$math:mean \$group/v3]}]]'

fn test_the_slot_map_span_is_max_65536_and_a_sixteenth_of_the_rows_capped_at_2_pow_21() {
	defer {
		g_fa_direct_off = false
		g_fa_direct_floor = 0
	}
	g_fa_direct_off = false
	g_fa_direct_floor = 0
	// H2O's 10 M rows: 625,000 values (id6's 100,000 fit; 65,536 before)
	assert fa_direct_span(10_000_000) == 625_000
	assert fa_direct_span(100_000) == 65_536
	assert fa_direct_span(0) == 65_536
	assert fa_direct_span(1_048_576) == 65_536
	assert fa_direct_span(1_600_000) == 100_000
	assert fa_direct_span(1_000_000_000) == 1 << 21
	g_fa_direct_floor = 1024
	assert fa_direct_span(60_000) == 3_750
	assert fa_direct_span(1_000) == 1024
	// the switch: the limit of before
	g_fa_direct_off = true
	assert fa_direct_span(10_000_000) == 65_536
	assert fa_direct_span(60_000) == 65_536
	// FaIntMap.widen reads the same limit
	g_fa_direct_off = false
	g_fa_direct_floor = 0
	mut im := FaIntMap{
		lim: fa_direct_span(10_000_000)
	}
	c := cx.column_of_ints([i64(1), 100_000])
	assert im.widen(c, 2), 'a slot map of 625,000 values refused a span of 100,000'
	assert im.m.len == 100_000
	mut im0 := FaIntMap{}
	assert !im0.widen(c, 2), 'a slot map of the old limit took a span of 100,000'
}

fn test_a_key_of_more_than_the_floor_values_finds_its_groups_at_its_value_when_rows_allow() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-direct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_direct_off = false
		g_fa_direct_floor = 0
	}
	caps_set_all()
	effects_trace_disable()
	for span in [u64(3000), 5000] {
		path := os.join_path(dir, 'g5-${span}.csv')
		os.write_file(path, fd_csv(60000, span)) or { panic(err) }
		prog := fd_program(path, fd_query)
		g_fused_workers = 0
		g_fa_direct_floor = 0
		walk := fd_eval(prog, true)
		assert !walk.starts_with('ERR '), walk.limit(200)
		// the floor lowered to 1,024: 60,000 rows allow 3,750 values
		g_fa_direct_floor = 1024
		for workers in [1, 2, 4] {
			g_fused_workers = workers
			g_fa_direct_off = false
			b_agg := g_fused_agg_runs
			b_wide := g_fa_direct_wide
			b_direct := g_fa_scan_direct_groups
			fused := fd_eval(prog, false)
			assert g_fused_agg_runs > b_agg, 'span ${span}, ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, 'span ${span}, ${workers} workers: the answer differs from the walker\'s'
			if workers == 1 {
				if span == 3000 {
					assert g_fa_direct_wide > b_wide, 'span 3,000 over 60,000 rows: the slot map did not span past the floor'
					assert g_fa_scan_direct_groups - b_direct >= 3000, 'span 3,000: ${g_fa_scan_direct_groups - b_direct} groups opened at their value'
				} else {
					assert g_fa_direct_wide == b_wide, 'span 5,000 over 60,000 rows (limit 3,750): the slot map spanned it'
				}
			}
			// the switch: the limit of before (65,536, past both spans), the same answer
			g_fa_direct_off = true
			b_wide_off := g_fa_direct_wide
			off := fd_eval(prog, false)
			assert off == walk, 'span ${span}, ${workers} workers, CX_FA_DIRECT off: the answer differs from the walker\'s'
			assert g_fa_direct_wide == b_wide_off, 'span ${span}, ${workers} workers: CX_FA_DIRECT off counted a wide slot map'
		}
	}
}
