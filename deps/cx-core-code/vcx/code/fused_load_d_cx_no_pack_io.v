module code

import cx

// The `-d cx_no_pack_io` twin of fused_load_notd_cx_no_pack_io.v: with io compiled out there is
// no file for csv:rows to read, so the load pass never runs.
fn eval_for_comp_fused_load(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) ?cx.Node {
	return none
}
