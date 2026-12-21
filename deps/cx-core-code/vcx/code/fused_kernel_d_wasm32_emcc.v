@[has_globals]
module code

import cx

// fused_kernel on wasm: no native tier, so no kernel; the V loop runs
fn fk_isum_chunk(ch &cx.Chunk, p &FlPlan, fp &FaPlan, rows int, pg &int, pcnt &int, psum &i64, pmx &i64, pmn &i64, pnn &int, one bool) (bool, bool) {
	return false, false
}

fn fk_isum_train(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan) {
}

const fk_on = false

__global g_fk_isum_trained = u64(0)
__global g_fk_isum_train_off = false

const fa_isum_train_env_name = 'CX_FA_ISUM_TRAIN'

fn fk_part_run(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, elo int, q int, nr int, tc &u32, unp u32, ng int, plg &int, mut g FaGroups, mut mm FkMemo) (int, int) {
	return 0, ng
}

fn fk_lay_run(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, elo int, q int, nr int, lcs []int, outs []voidptr, plg &int, psl &int, mut mm FkMemo) int {
	return 0
}

fn fk_gsum_chunk(nk int, kp &int, pg &int, vps []voidptr, raw []bool, acc &i64, hit &u8, tl &int) (bool, int) {
	return false, 0
}

fn fk_gkey_find(widths []int) voidptr {
	return unsafe { nil }
}

fn fk_gkey_run(f voidptr, t int, nk int, kp &int, ki []voidptr, st []int, pm []int, pg &int, cnt &int) int {
	return t
}

fn fk_arith_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	return none
}
