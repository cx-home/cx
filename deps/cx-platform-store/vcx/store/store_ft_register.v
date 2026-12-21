module store

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// store_ft_register.v — the store-coupled ft verb's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the store ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls store_ft_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-store** by the same
// first-match rule that sends store_ft.v there.

// store_ft_ring2_register — `ft-search-store` and `ft-search-store-with-opts`,
// the ft verbs that read a store (store_ft.v), so they live here, not in the
// Ring-1 ft pack. The rest of `ft`
// is Ring 1 and dispatches through its own static chain slot.
pub fn store_ft_ring2_register() {
	ring2_impure_register([
		// ft — the store-coupled verb relocated from the Ring-1 ft pack.
		'ft-search-store',
		'ft-search-store-with-opts',
	])
	// ── store-coupled ft verb (relocated from the Ring-1 ft pack) ────
	ring2_builtin_register(store_ft_ring2_builtin, 'ft')
	// cx-platform-store#183: the floors of its natives (store_min_args.v)
	store_min_args_register_ft()
}
