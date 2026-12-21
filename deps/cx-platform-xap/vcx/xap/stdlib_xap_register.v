module xap

import code {
	ring2_builtin_register,
	ring2_env_register_shared,
	ring2_impure_register,
	ring2_min_args_register,
	ring2_pkg_source_register,
}

// stdlib_xap_register.v — cx-platform/xap's registration — the host and the distribution half
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the xap host ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls xap_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-xap** by the same
// first-match rule that sends stdlib_xap.v there.

// xap_ring2_register — xap's purity classification, its two env-free
// dispatchers (the host and the distribution half share the `xap` prefix with
// disjoint names), its shared-env dispatcher and the pkg: module-source
// resolver the module loader probes.
fn xap_ring2_register() {
	// RS-24 (D34a): net's `.xap`-mode listener reaches this host through two
	// hooks net declares; installing them is part of the host's registration.
	xap_serve_register_net_hooks()
	ring2_impure_register([
		// xap (+ the dist half)
		'xap-bundle-members', 'xap-coord-publish', 'xap-coord-read', 'xap-derive',
		'xap-dial', 'xap-emit', 'xap-follow',
		'xap-host', 'xap-host-push', 'xap-license-verify', 'xap-off',
		'xap-on',
		'xap-pkg-catalog', 'xap-pkg-fetch', 'xap-pkg-install',
		'xap-pkg-publish', 'xap-pkg-requires-closure', 'xap-pkg-seal',
		'xap-pkg-verify', 'xap-push-encrypt', 'xap-push-keypair', 'xap-push-notify', 'xap-push-send', 'xap-push-vapid', 'xap-render', 'xap-resolve', 'xap-resolve-respond',
		'xap-revoke', 'xap-run', 'xap-serve', 'xap-state', 'xap-why-allowed',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(xap_stdlib_builtin, 'xap')
	ring2_builtin_register(xap_dist_stdlib_builtin, 'xap')
	// the floors of its natives (min_args.v; https://github.com/cx-home/cx-platform-xap/issues/40)
	ring2_min_args_register(xap_min_args)
	// ── env-aware, both chains (stdlib_builtin_env + try_…) ──────────
	ring2_env_register_shared(xap_stdlib_builtin_env, 'xap')
	// ── single-slot hooks ────────────────────────────────────────────
	ring2_pkg_source_register(xap_pkg_module_source)
}
