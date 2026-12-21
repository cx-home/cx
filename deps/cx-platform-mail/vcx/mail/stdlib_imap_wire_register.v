module mail

import code {
	ring2_builtin_register,
	ring2_env_register_main,
	ring2_impure_register,
}

// stdlib_imap_wire_register.v — cx-platform/imap's wire-half registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships imap ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls imap_wire_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-mail** by the same
// first-match rule that sends stdlib_imap_wire.v there.

// imap_wire_ring2_register — the impure half of cx-platform/imap (#1085).
pub fn imap_wire_ring2_register() {
	ring2_impure_register([
		// imap — the impure half of cx-platform/imap (#1085). Every one of
		// these dials, binds or writes a socket; the pure codec and the
		// whole state machine are Ring 1 and are NOT here, which is the
		// purity split imap.md §2.1 draws and §9.1's corpus depends on.
		'imap-connect', 'imap-logout', 'imap-list', 'imap-select', 'imap-unselect',
		'imap-status', 'imap-create', 'imap-delete', 'imap-rename', 'imap-subscribe',
		'imap-fetch', 'imap-search', 'imap-store', 'imap-copy', 'imap-move',
		'imap-expunge', 'imap-append', 'imap-sync', 'imap-idle', 'imap-noop',
		'imap-serve', 'imap-listen', 'imap-accept-iter', 'imap-exchange-op',
		'imap-respond', 'imap-notify', 'imap-stop',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(imap_wire_ring2_builtin, 'imap')
}

// imap_wire_ring2_register_env_main — imap-serve invokes a CX callable per
// store operation (the handler contract of imap.md §3.6), so it needs the
// evaluator's environment exactly as smtp-serve does. The composer's second
// phase; see stdlib_store_register.v for why.
pub fn imap_wire_ring2_register_env_main() {
	ring2_env_register_main(imap_wire_ring2_builtin_env, 'imap')
}

// imap_wire_capability_gated_prims — imap's rows of the security.md §2.1
// effect-point mirror (RULED: tables-1a; #827). Every name charges `net`.
pub fn imap_wire_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in imap_wire_gated_prims {
		t[n] = 'net'
	}
	return t
}
