module identity

import code {
	ring2_builtin_register,
	ring2_env_register_main,
	ring2_env_reset_register,
	ring2_impure_register,
}

// stdlib_authz_store_register.v — cx-platform/authz-store's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the journaled trust store ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls authz_store_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-identity** by the same
// first-match rule that sends stdlib_authz_store.v there.

// authz_store_ring2_register — the journaled TRUST STORE half of authz
// (RULED: RS-13). The DECISION half is Ring 1 and registers from
// vcx/code/ring1_register.v under the same `authz` prefix with disjoint
// names; the two dispatchers claim disjoint name sets, so the bucket order
// between them is immaterial.
pub fn authz_store_ring2_register() {
	ring2_impure_register([
		// authz-store — the journaled trust store (RULED: RS-13). The
		// decision half's own impure verbs (resolve-cap, verify-tier)
		// classify from ring1_register.v now.
		'authz-allocate', 'authz-allocation-expire', 'authz-approve',
		'authz-close', 'authz-commit', 'authz-debit', 'authz-delegate',
		'authz-grant-guardian', 'authz-meters',
		'authz-revoke', 'authz-store',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(authz_store_stdlib_builtin, 'authz')
	// ── per-program state resets (new_env) ───────────────────────────
	// (the decision half clears its own store registry from
	// ring1_register.v; this one clears the durable-tier side table.)
	ring2_env_reset_register(authz_store_reset)
}

// authz_store_ring2_register_env_main — stream 6 W6b: authz-commit executes
// the command body, so it needs the evaluator's environment. The composer's
// second phase; see stdlib_store_register.v for why.
pub fn authz_store_ring2_register_env_main() {
	ring2_env_register_main(authz_stdlib_builtin_env, 'authz')
}
