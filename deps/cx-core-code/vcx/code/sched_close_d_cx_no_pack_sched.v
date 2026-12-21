module code

// sched_close_by_handle — the `-d cx_no_pack_sched` twin of the sched module's
// close (stdlib_sched_notd_cx_no_pack_sched.v): with the scheduler compiled
// out no `sched/close` record can exist, so the dispatch in close_by_kind
// (eval.v) resolves to this no-op. Kept as a plain function pair rather than
// a closure so the wasm32 build never creates one (#1374).
fn sched_close_by_handle(hid int) ! {}

// program_env_finish — the pack-off twin: no timer can be armed, so a finished
// program is always torn down (#1597).
pub fn program_env_finish(mut env MatchEnv) {
	env.close()
}
