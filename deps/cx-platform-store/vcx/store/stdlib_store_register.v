module store

import code {
	ring2_builtin_register,
	ring2_env_register_main,
	ring2_impure_register,
}
import cxnet

// stdlib_store_register.v — cx-platform/store's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the store ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls store_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-store** by the same
// first-match rule that sends stdlib_store.v there.

// store_ring2_register — the store pack's purity classification and its
// env-free dispatcher.
pub fn store_ring2_register() {
	// Purity classification (stream 10): the IMPURE verb names of the store
	// pack, from each wrapping [?def]'s declared purity in stdlib/store.cx —
	// so a pure-required context (a fold reducer, a pure [?def]) reaching one
	// refuses loud instead of slipping the unclassified-callee=pure default.
	//
	// The parity gate (eval_semantics_umbrella_test.v,
	// test_ring2_impure_registration_parity) asserts every impure-declared
	// stdlib def reaches a callee the engine CLASSIFIES impure, so a new verb
	// added to the pack cannot silently slip back to the pure default.
	ring2_impure_register([
		// store (the whole verb surface is impure — mutable in-process state)
		'store-open', 'store-open-opts', 'store-put-doc', 'store-put-docs', 'store-put-doc-stream',
		'store-get-doc', 'store-put-doc-text', 'store-get-doc-text',
		'store-list-docs', 'store-iter-docs', 'store-query', 'store-source',
		'store-explain-query', 'store-facets', 'store-query-count', 'store-columns', 'store-get-alias-doc', 'store-sql', 'store-modify-doc', 'store-put-blob',
		'store-get-blob', 'store-delete-doc', 'store-exists',
		'store-capabilities', 'store-close', 'store-set-alias',
		'store-get-alias', 'store-list-aliases', 'store-delete-alias',
		'store-migrate', 'store-clone', 'store-push', 'store-pull',
		'store-pull-report', 'store-fetch', 'store-status', 'store-mounts',
		'store-config-reload', 'store-group-change', 'store-group-transfer', 'store-group-restore', 'store-group-move', 'store-shred-reach', 'store-register-replica', 'store-replica-pull', 'store-shred-reach-check', 'store-cold-copy', 'store-group-replica-move', 'store-placement-split', 'store-rebalance', 'store-log', 'store-verify', 'store-gc',
		'store-prune', 'store-rotate-kek', 'store-diff', 'store-reconcile',
		'store-reconcile-report', 'store-branch', 'store-branch-force',
		// what was the connector kit's ADMISSION half (#1430, RULED:
		// 728-CK-1 … CK-10, 1085-e), moved DOWN into store by RS-6 (#1589,
		// #1591 item 9): the spend ledger and the capability check at the
		// effect point. Impure for the same reason the rest of the pack is,
		// and the guard records on the effects-trace witness.
		'store-cap-guard', 'store-spend-record', 'store-spend-window',
		'store-spend-release',
		// the corpus-lane store-wire fixture (cx-private#1939, BAR-1939 = (a))
		'store-serve-local', 'store-principal-opts',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(store_stdlib_builtin, 'store')
	// cx-platform-store#183: the floors of its natives (store_min_args.v)
	store_min_args_register_store()
	// RS-6 (#1589, #1591 item 9): the admission half of what was the connector
	// kit's native code, registered under the `store` pack it now belongs to.
	// The `_ring2_builtin` spelling is the tree's own for a SECOND dispatcher
	// of a module that already has one (`imap_wire_ring2_builtin`,
	// `store_ft_ring2_builtin`) — `stdlib-catalog-gate` reads every
	// `<x>_stdlib_builtin` token in a register file as a catalog module `<x>`
	// owing a spec of its own, so the other spelling would invent one. Writing
	// that spelling even in a COMMENT reds the gate: it scans the file's text,
	// not its code (measured on this branch, run 10).
	ring2_builtin_register(store_connector_ring2_builtin, 'store')
	// cx-platform-net#22: the store is [?http-service]'s blob source — the
	// [immutable-content prefix= store=] clause reads through these
	// (store_blob_source.v). net cannot import the store, so it is a hook.
	cxnet.register_blob_source_hook(store_blob_source_check, store_blob_source_read)
	// cx-platform-store#41: cx-stdlib/graph's store verbs (graph.md §3.4,
	// store.md §6.10) — the in-memory verbs are ring 1, these read a store
	ring2_impure_register(['graph-match-store', 'graph-join-store', 'graph-reach-store'])
	ring2_builtin_register(store_graph_ring2_builtin, 'graph')
}

// store_ring2_register_env_main — the MAIN env chain only. It is a registrar
// of its own because the composer runs the main env chain as a second phase:
// no single family order preserves both chains (store precedes smtp in the
// env-free chain and follows it here), and preserving both exactly is what
// makes the split a no-op.
pub fn store_ring2_register_env_main() {
	ring2_env_register_main(store_stdlib_builtin_env, 'store')
}
