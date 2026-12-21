@[has_globals]
module code

import cx
import os

// fused_agg_calc_par.v — cx-core-code#309: fl_agg_filtered's computed bindings and key parts over
// the gathered rows, read on the workers. Each gathered chunk's vectors (fl_vec of a binding's
// arithmetic, a lookup, a slice) were read chunk after chunk on the caller's thread — TPC-H q09
// at SF1 on box-p: 15 of the caller's 36 query ms; here a worker reads a range of chunks and the
// caller joins the vectors into the chunks' columns in chunk order, as before.

// g_fl_calc_par counts the groupings whose gathered chunks' vectors were read on the workers
// (fused_agg_calc_par_test.v). fl_calc_par_env_off (CX_FUSED_CALC_PAR=0) and g_fl_calc_par_off (a
// test's): chunk after chunk on the caller's thread, as before (a measurement reads both).
__global g_fl_calc_par = u64(0)
__global g_fl_calc_par_off = false

const fl_calc_par_env_off = os.getenv('CX_FUSED_CALC_PAR') == '0'

// FlCalcChunk is one gathered chunk's vectors: `cv` its computed bindings' (in `calc`'s order),
// `kv` its key parts' (in `kcalc`'s); `ok` false when a kernel declined one (the grouping is then
// the grouped pass's, as when the caller's thread met the same refusal).
struct FlCalcChunk {
mut:
	ok bool
	cv []FlVec
	kv []FlVec
}

// FlCalcPart is one worker's range of chunks.
struct FlCalcPart {
	chunks []FlCalcChunk
}

// fl_calc_range reads chunks [c_lo, c_hi) of the gathered list `lf`.
fn fl_calc_range(lf &cx.ShapedRecordList, exprs2 []FlExpr, key2 []FlExpr, calc []int, kcalc []int, c_lo int, c_hi int) FlCalcPart {
	mut out := []FlCalcChunk{cap: c_hi - c_lo}
	// piece P23 (slice G): the lanes are copied into the bindings' columns — the arena's (sg_calc_on)
	g_sg_calc++
	defer {
		g_sg_calc--
	}
	for ci in c_lo .. c_hi {
		ch := lf.chunks[ci]
		mut r := FlCalcChunk{
			ok: true
		}
		for j in calc {
			v := fl_vec(ch, exprs2[j]) or {
				r.ok = false
				break
			}
			r.cv << v
		}
		for x in kcalc {
			if !r.ok {
				break
			}
			v := fl_vec(ch, key2[x]) or {
				r.ok = false
				break
			}
			r.kv << v
		}
		out << r
	}
	return FlCalcPart{
		chunks: out
	}
}

// fl_calc_vecs answers every chunk's vectors, read on fused_workers(…) workers by chunk ranges, in
// chunk order — or none (an empty list) for one worker and with the switch off: the caller reads
// them itself.
fn fl_calc_vecs(lf &cx.ShapedRecordList, exprs2 []FlExpr, key2 []FlExpr, calc []int, kcalc []int) []FlCalcChunk {
	nch := lf.chunks.len
	nw := fused_workers(nch)
	if fl_calc_par_env_off || g_fl_calc_par_off || nw <= 1 {
		return []FlCalcChunk{}
	}
	mut parts := []FlCalcPart{len: nw}
	fw_run_pass(nw, fn [lf, exprs2, key2, calc, kcalc, nch, nw, mut parts] (w int) {
		parts[w] = fl_calc_range(lf, exprs2, key2, calc, kcalc, nch * w / nw, nch * (w + 1) / nw)
	})
	mut out := []FlCalcChunk{cap: nch}
	for pt in parts {
		out << pt.chunks
	}
	g_fl_calc_par++
	return out
}
