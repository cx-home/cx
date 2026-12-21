module xap

import code {
	ring2_env_register_main,
	ring2_impure_register,
}

// coordination_register.v — cx-platform/flow's one act seam, registered
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships flow's act seam ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls flow_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-xap** by the same
// first-match rule that sends coordination.v there.

// flow_ring2_register — cx-platform/flow's purity row.
//
// FLAG (extract-flow/REPORT.md F-F2, unchanged by RS-18): flow is a pure-CX
// package (`modules.cxd` reads `code=none`) except for this ONE
// module-internal builtin, whose body is in `coordination.v` — a file
// `repos.cxd` sends to cx-platform-xap by the `vcx/platform/` catch-all. The
// naming rule puts this register file beside that body, so flow's
// registration lands where flow's dispatcher already is. Moving BOTH to
// cx-platform-flow is F-F2's decision, not this one's.
fn flow_ring2_register() {
	ring2_impure_register([
		// flow — the ONE act-performing seam of cx-platform/flow (#1265 W1,
		// RULED: 1265-PB-1): it invokes a command body, so a pure-required
		// context reaching it must refuse loud rather than slip the
		// unclassified-callee=pure default.
		'flow-perform',
	])
}

// flow_ring2_register_env_main — #1265 W1-B (RULED: 1265-PB-1):
// cx-platform/flow's ONE act seam — flow-perform brackets the [requires-at]
// admission around ONE command invocation, so it needs the env-aware hook
// exactly as authz-commit does. The composer's second phase; see
// stdlib_store_register.v for why.
fn flow_ring2_register_env_main() {
	ring2_env_register_main(flow_stdlib_builtin, 'flow')
}
