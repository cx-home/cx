@[has_globals]
module code

import os

// fused_probe_rows.v — cx-core-code#309 piece 92 (probe_rows; TPC-H q14, cx build --native): a join
// whose one reader keeps only the left rows its leading [where]s admit (fj_pre_keep, a byte a left
// row: fused_join_where.v) probed only those, but read every row's byte to find them — q14's 6
// million lines for one month, fj_probe 131 samples of the query window (cell box-1-cea43, x20 with
// names per repetition, box-1 arm64). The probe (fj_probe) now walks each chunk's kept rows, found
// eight bytes a read (fj_keep_rows), in row order: every match is the one it was (both tiers: the
// one join).
//
// g_fj_probe_rows counts the joins whose probe walked the kept rows (fused_probe_rows_test.v);
// fj_probe_rows_env_off (CX_FUSED_PROBE_ROWS=0) and g_fj_probe_rows_off (a test's): every row's byte
// read, as before (a measurement reads both).
__global g_fj_probe_rows = u64(0)
__global g_fj_probe_rows_off = false

const fj_probe_rows_env_off = os.getenv('CX_FUSED_PROBE_ROWS') == '0'

@[inline]
fn fj_probe_rows_on() bool {
	return !fj_probe_rows_env_off && !g_fj_probe_rows_off
}

// fj_keep_rows writes into `idx` the rows i of [0, rows) whose byte keep[row0 + i] is set, in
// order, and answers their count: eight bytes a read, a read of none skipped whole.
@[direct_array_access]
fn fj_keep_rows(keep &u8, row0 int, rows int, mut idx []int) int {
	mut n := 0
	unsafe {
		p := keep + row0
		pi := &int(idx.data)
		mut i := 0
		for i + 8 <= rows {
			mut w := u64(0)
			vmemcpy(&w, p + i, 8)
			if w != 0 {
				for j in 0 .. 8 {
					if p[i + j] != 0 {
						pi[n] = i + j
						n++
					}
				}
			}
			i += 8
		}
		for i < rows {
			if p[i] != 0 {
				pi[n] = i
				n++
			}
			i++
		}
	}
	return n
}
