module fabric

import code {
	Ring2SubOps,
	ring2_builtin_register,
	ring2_env_register_shared,
	ring2_impure_register,
	ring2_sub_ops_register,
}

// stdlib_fabric_register.v — cx-platform/fabric's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the fabric ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls fabric_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-fabric** by the same
// first-match rule that sends stdlib_fabric.v there.

// fabric_ring2_register — the fabric pack's purity classification, its
// env-free and shared-env dispatchers, and its durable-plane subscription
// kind.
pub fn fabric_ring2_register() {
	ring2_impure_register([
		// fabric
		'fabric-ack', 'fabric-close', 'fabric-declare', 'fabric-emit', 'fabric-observe',
		'fabric-open', 'fabric-publish', 'fabric-request', 'fabric-respond',
		'fabric-serve', 'fabric-subscribe',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(fabric_stdlib_builtin, 'fabric')
	// ── env-aware, both chains (stdlib_builtin_env + try_…) ──────────
	ring2_env_register_shared(fabric_stdlib_builtin_env, 'fabric')
	// #762 V2: fabric's durable-plane subscription.
	ring2_sub_ops_register('fabric-sub', Ring2SubOps{
		receive: fab_sub_contract_receive
		ready:   fab_sub_contract_ready
	})
}
