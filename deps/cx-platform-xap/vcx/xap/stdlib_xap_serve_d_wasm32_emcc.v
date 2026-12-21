module xap
import code {
	MatchEnv,
	mk_err,
}

import cx

// stdlib_xap_serve_d_wasm32_emcc.v — wasm32_emcc build stub for `[$xap:serve]`.
//
// The real cx-xap web bridge (stdlib_xap_serve_notd_wasm32_emcc.v) binds the
// picoev listener, which is not linked under `-d wasm32_emcc` (same rationale
// as services_listener_d_wasm32_emcc.v). Surface a clean error rather than a
// silent no-op so an accidental call in the playground is obvious.
fn xap_serve(args []cx.Node, mut env MatchEnv) ?cx.Node {
	return mk_err(xap_err_arg_invalid, 'E_XAP_SERVE_UNAVAILABLE: [\$xap:serve] needs the native socket engine (picoev is not linked under -d wasm32_emcc); run cx natively')
}

// §3.1.2 push seam — no /events feed exists on this target; commits still
// fold, there is just no held reader to push to.
fn xap_push_live(rt_id int, mut env MatchEnv) {
}

// #604: no threads under -d wasm32_emcc — the persist runs inline (the
// pre-#604 behavior; correct, just synchronous on this target).
fn xap_ckpt_persist_dispatch(snap XapCkptSnap) {
	xap_ckpt_persist_run(snap)
}

// §3.1.2 source pumps ride threads + the socket engine; refuse cleanly.
fn xap_start_source_pumps(rt_id int, sources []cx.Node, tenant string, mut env MatchEnv) ?cx.Node {
	return mk_err(xap_err_arg_invalid, 'E_XAP: run {sources: …} needs the native engine (threads/sockets are not linked under -d wasm32_emcc); run cx natively')
}

// #994 boot ordering: no pump can be held on this target — a `sources:`
// binding refused above and run assembly returned before either of these is
// reachable with anything to do.
fn xap_arm_source_pumps(rt_id int) {
}

fn xap_abandon_source_pumps(rt_id int, why string) {
}

// #1727: no pump ever runs on this target (sources: refuses above), so a
// runtime's close has none to drain and no subscription of theirs to release.
fn xap_stop_source_pumps(rt_id int) []XapPumpSub {
	return []XapPumpSub{}
}

// xap_serve_init_globals / xap_serve_register_net_hooks — wasm no-op twins of
// the notd variant's (RS-24): the globals they seed and the listener hooks
// they install live in files this build excludes.
fn xap_serve_init_globals() {
}

fn xap_serve_register_net_hooks() {
}

// cx-platform-xap#29: no threads under -d wasm32_emcc, so no background
// follow: a bound runtime here still folds another writer's entries below
// each of its commits and at [$xap:follow] (xap.md §3.1.1 rules 1 and 3).
fn xap_start_follow(rt_id int, mut env MatchEnv) ?cx.Node {
	return none
}
