module code

import os

// fused_rowpass_test.v — https://github.com/cx-home/cx-core-code/issues/339 S5b (piece P5
// fa-rowpass; H2O g5: sums of two int columns and a float column by id6 at one worker). A
// grouping's scan that is the pass's one part (one worker, no claim: its range is every chunk)
// folds the counts and every int sum in ONE walk of a chunk's rows with the checked add only —
// no prefix maxima / minima, which only the merge's cross-range check reads, and a one-part
// merge adds a part's sums to zero. A mean's value and its prefix stay inside ±2^53 (the guard
// the merge read from the prefix extremes moves into the walk). g_fa_rowpass_chunks counts the
// chunks walked so; CX_FA_ROWPASS=0 (g_fa_rowpass_off) takes the walks of before. The answers
// are the walker's, byte for byte, on 1 and 4 workers, switch on and off — an overflow and a
// mean's prefix past 2^53 included (the walker's refusal / answer).

fn frp_csv(rows int, big bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id6,v1,v2,v3,v4'
	mut x := u64(339055)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		// v4: a value near 2^51 a row (big): a group's prefix passes 2^53 by its fifth row
		v4 := if big { i64(2251799813685248) + i64(r[0] % 7) } else { i64(r[0] % 1000) - 500 }
		// id6: 30,000 values, so a chunk opens more than fa_part_min_groups groups and the scan at
		// one worker takes no segment claim (H2O g5's 100,000; fp.seg false at one worker)
		sb << '${r[0] % 30000 + 1},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f},${v4}'
	}
	return sb.join('\n') + '\n'
}

fn frp_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id6: [cast \$r.id6 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float], v4: [cast \$r.v4 :int]}]]]\n  ${q}]"
}

fn frp_eval(prog string, walker bool) string {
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

// g5's shape and a mean of an int column (the guard's column)
const frp_g5 = '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [= \$v4 \$r.v4] [group-by \$r.id6] [yield {id6: \$key, v1: [\$sum \$group/v1], v2: [\$sum \$group/v2], v3: [\$sum \$group/v3], m4: [\$math:mean \$group/v4]}]]]'

// an int sum only (no laid-out column): the scan's int walk alone
const frp_isum = '[?to-array [?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v4 \$r.v4] [group-by \$r.id6] [yield {id6: \$key, n: \$count, v1: [\$sum \$group/v1], v4: [\$sum \$group/v4]}]]]'

fn frp_check(tag string, path string, q string, want_onepass bool) {
	prog := frp_program(path, q)
	for workers in [1, 4] {
		g_fused_workers = workers
		for off in [false, true] {
			g_fa_rowpass_off = off
			walk := frp_eval(prog, true)
			before := g_fa_rowpass_chunks
			fused := frp_eval(prog, false)
			walked := g_fa_rowpass_chunks - before
			assert walk == fused, '${tag} on ${workers} (switch off ${off}): the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if workers == 1 && !off && want_onepass {
				assert walked > 0, '${tag}: the one-part scan did not fold its chunks in one row walk'
			} else if workers > 1 || off {
				assert walked == 0, '${tag} on ${workers} (switch off ${off}): ${walked} chunks took the one-part row walk'
			}
		}
	}
}

fn test_a_one_part_scan_folds_the_counts_and_int_sums_in_one_row_walk() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rowpass-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_rowpass_off = false
	}
	caps_set_all()
	effects_trace_disable()
	p := os.join_path(dir, 'g5.csv')
	// 150,000 rows: three chunks (chunk_rows_max 65,536), 30,000 groups
	os.write_file(p, frp_csv(150000, false)) or { panic(err) }
	frp_check('g5', p, frp_g5, true)
	frp_check('isum', p, frp_isum, true)
}

fn test_a_one_part_row_walk_keeps_the_mean_guard_and_the_overflow_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rowpass-big-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_rowpass_off = false
	}
	caps_set_all()
	effects_trace_disable()
	p := os.join_path(dir, 'big.csv')
	// v4 near 2^51 a row over ~5 rows a group: the mean's prefix passes 2^53 (the pass leaves the
	// comprehension; the walker answers) — on and off the same answer
	os.write_file(p, frp_csv(150000, true)) or { panic(err) }
	frp_check('mean-guard', p, frp_g5, false)
	// the int sum of the same column does not refuse (2^51 x ~5 is far inside i64): one walk
	frp_check('big-sum', p, frp_isum, true)
}

// the switches' names: CX_FA_ROWPASS (this walk) and CX_FA_ISUM_TRAIN (the training run's
// fa-isum units, fused_kernel) are read once at start
fn test_the_rowpass_switch_is_named() {
	assert fa_rowpass_env_name == 'CX_FA_ROWPASS'
	assert fa_isum_train_env_name == 'CX_FA_ISUM_TRAIN'
}
