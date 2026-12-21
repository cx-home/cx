module store

import code {
	Ring2SubOps,
	ring2_builtin_register,
	ring2_env_register_shared,
	ring2_impure_register,
	ring2_sub_ops_register,
}

// stdlib_journal_register.v — cx-platform/journal's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the journal ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls journal_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-store** by the same
// first-match rule that sends stdlib_journal.v there.

// journal_ring2_register — the journal pack's purity classification, its
// env-free and shared-env dispatchers, and the tail-follow subscription kind.
pub fn journal_ring2_register() {
	// Purity classification (stream 10): the IMPURE verb names of the journal
	// pack, from each wrapping [?def]'s declared purity in stdlib/journal.cx
	// — so a pure-required context (a fold reducer, a pure [?def]) reaching
	// one refuses loud instead of slipping the unclassified-callee=pure
	// default.
	ring2_impure_register([
		// journal (everything except the pure reads: head, fold-value,
		// temporal-slice, upcast, lineage-path, overlaps, contains-instant)
		'journal-open', 'journal-attach', 'journal-close', 'journal-append',
		'journal-append-all',
		'journal-read', 'journal-slice', 'journal-since', 'journal-query',
		'journal-source', 'journal-head-fresh', 'journal-subscribe',
		'journal-seq-at', 'journal-streams', 'journal-fold',
		'journal-fold-slice', 'journal-legal-holds', 'journal-erase-subject',
		'journal-ingest-stream', 'journal-register-replica',
		'journal-deregister-replica', 'journal-apply-erasures', 'journal-replicate',
		'journal-shred-generation',
		'journal-replay', 'journal-dry-run', 'journal-verify',
		'journal-verify-slice', 'journal-coherence', 'journal-snapshot',
		'journal-snapshot-verify', 'journal-fold-from', 'journal-resnapshot',
		'journal-retain', 'journal-compact',
		// distributed_store.md §5.3 (cx-platform-store#18 window 9)
		'journal-txn', 'journal-txn-read', 'journal-txn-append',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(journal_stdlib_builtin, 'journal')
	// cx-platform-store#183: the floors of its natives (store_min_args.v)
	store_min_args_register_journal()
	// ── env-aware, both chains (stdlib_builtin_env + try_…) ──────────
	ring2_env_register_shared(journal_stdlib_builtin_env, 'journal')
	// #762 V2: the local journal tail-follow (U1.13a).
	ring2_sub_ops_register('journal-sub', Ring2SubOps{
		receive: jrn_sub_receive
		ready:   jrn_sub_ready
	})
}
