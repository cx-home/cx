module cxnet

import code {
	ring2_builtin_register,
	ring2_env_register_shared,
	ring2_impure_register,
	ring2_min_args_register,
}

// stdlib_http_serve_register.v — cx-platform/http's SERVE-half registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the http server ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls http_serve_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-net** by the same
// first-match rule that sends stdlib_http_serve.v there.

// http_serve_ring2_register — seam H: only the SERVE half of http is above
// the rings. The client half (http_client_stdlib_builtin) is the Ring-1
// http-client pack, chained directly in stdlib_dispatch.v and classified
// through the Ring-1 table.
pub fn http_serve_ring2_register() {
	ring2_impure_register([
		// http — the SERVE half only (seam H: the client half is the
		// Ring-1 http-client pack, classified through the Ring-1 table).
		'http-accept-iter', 'http-exchange-request', 'http-heartbeat',
		'http-listen', 'http-respond', 'http-send-event', 'http-serve',
		'http-sse', 'http-sse-publish', 'http-stop',
		// §3.7's server half (#1086/#1461, RULED: 1461-a): ws-accept writes the
		// 101 and hands back a held-open connection, so it is impure like every
		// other verb on this line. Its nine siblings DIAL rather than serve and
		// are the Ring-1 client pack's, classified by capability_gated_prims().
		'http-ws-accept',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(http_serve_stdlib_builtin, 'http')
	// the floors of its natives (min_args.v; cx-platform-net#35)
	ring2_min_args_register(http_serve_min_args)
	// ── env-aware, both chains (stdlib_builtin_env + try_…) ──────────
	ring2_env_register_shared(http_stdlib_builtin_env, 'http')
	// io's http:// and https:// addresses are carried by this family over
	// core's http client (DESIGN-2125 §3.1 / §3.4); the carrier is installed
	// by io_carriers_install (io_carriers.v), linked by need (cx-private#2125
	// P10X), never from here
}

// http_serve_capability_gated_prims — the serve half's rows of the
// security.md §2.1 effect-point mirror (RULED: tables-1a; #827). Every name
// charges `net`, verified at its guard site: stdlib_http_serve.v gates each
// with cap_guard('net', resource) before any work; the introspection prims
// take no capability and are deliberately absent.
pub fn http_serve_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in http_serve_gated_prims {
		t[n] = 'net'
	}
	return t
}
