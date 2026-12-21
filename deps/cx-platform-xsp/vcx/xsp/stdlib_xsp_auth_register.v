module xsp

import code {
	ring2_builtin_register,
}

// stdlib_xsp_auth_register.v — cx-platform/xsp-auth's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the xsp handshake ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls xsp_auth_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-identity** by the same
// first-match rule that sends stdlib_xsp_auth.v there.

// xsp_auth_ring2_register — the xsp handshake natives (RS-15 names the module
// cx-platform/xsp-auth). They register under the same `xsp` prefix as the
// Ring-1 FRAME codec (vcx/code/ring1_register.v); the two dispatchers claim
// disjoint names, so the bucket order between them is immaterial.
//
// This family declares no impure rows of its own: its verbs classify through
// the frame codec's own [?def] bodies (cx-core-code's stdlib/xsp.cx).
pub fn xsp_auth_ring2_register() {
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(xsp_auth_stdlib_builtin, 'xsp')
}
