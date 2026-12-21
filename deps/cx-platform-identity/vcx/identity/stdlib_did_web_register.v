module identity

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// stdlib_did_web_register.v — cx-platform/did-web's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships did:web resolution ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls did_web_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-identity** by the same
// first-match rule that sends stdlib_did_web.v there.

// did_web_ring2_register — the half RS-14 left above the rings. Its names are
// `did-web-*`, whose index prefix is `did` — the same bucket the Ring-1 `did`
// dispatcher claims (vcx/code/ring1_register.v), with a disjoint name set.
pub fn did_web_ring2_register() {
	ring2_impure_register([
		// did-web
		'did-web-resolve',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(did_web_stdlib_builtin, 'did')
}
