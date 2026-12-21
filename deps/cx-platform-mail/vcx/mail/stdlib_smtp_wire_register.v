module mail

import code {
	ring2_builtin_register,
	ring2_env_register_main,
	ring2_impure_register,
}

// stdlib_smtp_wire_register.v — cx-platform/smtp's wire-half registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships smtp ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls smtp_wire_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-mail** by the same
// first-match rule that sends stdlib_smtp_wire.v there.

// smtp_wire_ring2_register — the impure half of cx-platform/smtp (#1085).
pub fn smtp_wire_ring2_register() {
	// the link kit registers mail's families here, inside the mail pack's
	// line, instead of in init() (module_init.v; cx-private#2008)
	$if cx_kit ? {
		mail_families_register()
	}
	ring2_impure_register([
		// smtp — the impure half of cx-platform/smtp (#1085). Every one of
		// these dials, binds or writes a socket; the pure codec and the
		// whole state machine are Ring 1 and are NOT here, which is the
		// purity split smtp.md §2.1 draws and §9.1's corpus depends on.
		'smtp-submit', 'smtp-connect', 'smtp-send', 'smtp-reset', 'smtp-quit',
		'smtp-serve', 'smtp-listen', 'smtp-accept-iter', 'smtp-exchange-delivery',
		'smtp-respond', 'smtp-stop', 'smtp-test-server', 'smtp-test-server-messages',
		'smtp-test-server-stop',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(smtp_wire_stdlib_builtin, 'smtp')
}

// smtp_wire_ring2_register_env_main — smtp-serve invokes a CX callable per
// delivery (the handler contract of smtp.md §3.6), so it needs the
// evaluator's environment exactly as authz-commit and flow-perform do. The
// composer's second phase; see stdlib_store_register.v for why.
pub fn smtp_wire_ring2_register_env_main() {
	ring2_env_register_main(smtp_wire_stdlib_builtin_env, 'smtp')
}

// smtp_wire_capability_gated_prims — smtp's rows of the security.md §2.1
// effect-point mirror (RULED: tables-1a; #827). Every name charges `net`.
pub fn smtp_wire_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in smtp_wire_gated_prims {
		t[n] = 'net'
	}
	return t
}
