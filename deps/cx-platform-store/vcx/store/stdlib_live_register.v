module store

import code {
	Ring2SubOps,
	ring2_builtin_register,
	ring2_env_register_main,
	ring2_impure_register,
	ring2_sub_ops_register,
}

// stdlib_live_register.v — cx-platform/live's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the live plane ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls live_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-store** by the same
// first-match rule that sends stdlib_live.v there.

// live_ring2_register — the live pack's purity classification, the
// delivery.md §4 consumption arms of its observe handle, and its env-free
// (pure ingest helper) dispatcher.
pub fn live_ring2_register() {
	ring2_impure_register([
		// live
		'live-adapt-poll', 'live-ingest', 'live-read',
	])
	// the delivery.md §4 consumption seam: live-sub is the FIRST registered
	// subscription kind — [?receive]/[?select]/[?close] accept the observe
	// handle (#762 generalizes the same arms across every §4 instance).
	ring2_sub_ops_register('live-sub', Ring2SubOps{
		receive: live_sub_receive
		ready:   live_sub_ready
	})
	// live's env-free arm (the pure ingest helpers — lower).
	ring2_builtin_register(live_stdlib_builtin, 'live')
}

// live_ring2_register_env_main — live modes (stream 3, #675) — env-aware: the
// L99 executor threads env. The composer's second phase; see
// stdlib_store_register.v for why the main env chain is its own phase.
//
// (live's subscription registry is NOT reset per program: new_env is also the
// L99 sandbox constructor — planar_query_execute builds one per execution —
// and a receive executes the query, so a reset would wipe the registry
// mid-subscription. live-subs are process-global handles, exactly like
// fabric's.)
pub fn live_ring2_register_env_main() {
	ring2_env_register_main(live_stdlib_builtin_env, 'live')
}
