module identity

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// stdlib_vc_revocation_register.v — cx-platform/vc-revocation's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the revocation journal ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls vc_revocation_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-identity** by the same
// first-match rule that sends stdlib_vc_revocation.v there.

// vc_revocation_ring2_register — the half RS-14 left above the rings. Its
// names are `vc-revocation-*`, whose index prefix is `vc` — the same bucket
// the Ring-1 `vc` dispatcher claims (vcx/code/ring1_register.v), with a
// disjoint name set.
pub fn vc_revocation_ring2_register() {
	ring2_impure_register([
		// vc-revocation
		'vc-revocation-revoke', 'vc-revocation-revoked-set',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(vc_revocation_stdlib_builtin, 'vc')
}
