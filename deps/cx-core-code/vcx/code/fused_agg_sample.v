@[has_globals]
module code

import cx
import os

// fused_agg_sample.v — cx-core-code#309: fl_agg_filtered's question "do the [where]s keep more
// than half the list?" (then a grouping with computed bindings is the grouped pass's) answered
// from three chunks before every kept row of the list is selected. TPC-H q01 keeps 5.9 of 6.0
// million rows: their 47 MB row list was made on the workers, joined on the caller's thread and
// dropped (6 of the caller's 19 ms at SF1 on box-p).

// g_fl_agg_sampled counts the groupings left to the grouped pass from their sample
// (fused_agg_sample_test.v). fl_agg_sample_env_off (CX_FUSED_AGG_SAMPLE=0) and g_fl_agg_sample_off
// (a test's): every kept row is selected first, as before (a measurement reads both).
// fl_agg_sample_min_chunks: a shorter list is selected whole.
__global g_fl_agg_sampled = u64(0)
__global g_fl_agg_sample_off = false

const fl_agg_sample_env_off = os.getenv('CX_FUSED_AGG_SAMPLE') == '0'

const fl_agg_sample_min_chunks = 4

// fl_agg_sample_most answers whether the [where]s of plan `p` keep more than half the rows of the
// first, the middle and the last chunk of `l` (fs_kept_range, as the whole selection judges them).
// false for a short list, with the switch off, and when a sampled chunk declines (the whole
// selection then declines as it did).
fn fl_agg_sample_most(l &cx.ShapedRecordList, p &FlPlan) bool {
	nch := l.chunks.len
	if fl_agg_sample_env_off || g_fl_agg_sample_off || nch < fl_agg_sample_min_chunks {
		return false
	}
	mut kept := i64(0)
	mut rows := i64(0)
	for ci in [0, nch / 2, nch - 1] {
		part := fs_kept_range(l, &p.sf, p.cmps, ci, ci + 1)
		if part.bail {
			return false
		}
		kept += part.rows.len
		rows += l.chunks[ci].rows
	}
	if kept * 2 <= rows {
		return false
	}
	g_fl_agg_sampled++
	return true
}
