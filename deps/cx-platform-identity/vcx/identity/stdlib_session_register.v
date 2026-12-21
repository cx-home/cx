module identity

import code {
	ring2_builtin_register,
	ring2_env_reset_register,
	ring2_args_unkept_register,
	ring2_direct_register,
	ring2_impure_register,
	ring2_min_args_register,
}

// stdlib_session_register.v — cx-platform/session's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships sessions ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls session_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-identity** by the same
// first-match rule that sends stdlib_session.v there.

// session_ring2_register — the session pack's purity classification, its
// env-free dispatcher and its per-program server-held-state reset.
pub fn session_ring2_register() {
	ring2_impure_register([
		// session
		'session-attach', 'session-attach-cookie', 'session-attach-did',
		'session-attach-guest', 'session-attach-oidc', 'session-attach-saml',
		'session-attach-service', 'session-attach-token',
		'session-attach-xsp',
		'session-by-client',
		'session-by-id', 'session-by-name', 'session-csrf-verify',
		'session-detach', 'session-detach-client', 'session-from-cookie',
		'session-link', 'session-linked-principal',
		'session-list', 'session-of', 'session-pending-put', 'session-pending-take',
		'session-reap', 'session-replay-claim', 'session-rotate', 'session-set-cookie',
		'session-touch', 'session-unlink',
		// what was the connector kit's CREDENTIAL half (#1430, RULED:
		// 728-CK-1 … CK-10, 1085-e), moved DOWN into identity by RS-6 (#1589,
		// #1591 item 9) and classified under its new names: the credential
		// binding and the token store (the secret handle retired, #1678). Every one is impure:
		// the registry is process state with a lifetime longer than any one
		// evaluation.
		'session-binding-open', 'session-binding-close', 'session-binding-doc',
		'session-binding-client', 'session-token-get', 'session-token-put',
		'session-token-mint-count',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(session_stdlib_builtin, 'session')
	// RS-6 (#1589, #1591 item 9): the credential half of what was the connector
	// kit's native code, registered under the `session` pack it now belongs to.
	// A second dispatcher on one prefix is the shape `xap` and `xsp` already
	// use; the index buckets both and the chain order is the registration
	// order. The `_ring2_builtin` spelling is the catalog-gate rule:
	// `stdlib-catalog-gate` reads every `<x>_stdlib_builtin` in a register file
	// as a catalog module `<x>` owing a spec of its own, and this is session's
	// dispatcher, not a module named `identity_credential`.
	ring2_builtin_register(identity_credential_ring2_builtin, 'session')
	// the floors of its natives (min_args.v; https://github.com/cx-home/cx-platform-identity/issues/5)
	ring2_min_args_register(session_min_args)
	// the token store's natives read their arguments during the call and keep
	// none of the argument array (a put keeps the value node, copied): a compiled
	// effectful run hands them arguments in its own slots, and a token read
	// allocates no argument array (https://github.com/cx-home/cx-core-code/issues/443)
	ring2_args_unkept_register(['session-token-get', 'session-token-put', 'session-token-mint-count'])
	// the binding and token natives are this dispatcher's alone (no core builtin,
	// env hook or other session dispatcher answers one): a call is handed to it
	// without the chain walk (https://github.com/cx-home/cx-core-code/issues/443)
	ring2_direct_register(['session-binding-open', 'session-binding-close', 'session-binding-doc',
		'session-binding-client', 'session-token-get', 'session-token-put', 'session-token-mint-count'],
		identity_credential_ring2_builtin)
	// ── per-program state resets (new_env) ───────────────────────────
	ring2_env_reset_register(session_reset_state)
}
