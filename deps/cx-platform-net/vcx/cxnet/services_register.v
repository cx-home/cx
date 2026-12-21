module cxnet

import code {
	ring2_client_call_register,
	ring2_directive_register,
	ring2_wait_for_service_register,
}

// services_register.v — the services directive family's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the services directives ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls services_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-net** by the same
// first-match rule that sends services.v there.

// services_ring2_register — the [?directive] family the evaluator's
// eval_directive match probes the registry for, plus the two single-slot
// hooks services.v fills.
pub fn services_ring2_register() {
	// ── the services directive family (eval's match probes the map) ──
	ring2_directive_register('http-service', eval_http_service)
	ring2_directive_register('service-handle', eval_service_handle)
	ring2_directive_register('stop', eval_stop)
	ring2_directive_register('http-client', eval_http_client)
	ring2_directive_register('test-service-client', eval_test_service_client)
	ring2_directive_register('test-tls-config', eval_test_tls_config_directive)
	// ── single-slot hooks ────────────────────────────────────────────
	ring2_wait_for_service_register(wait_for_service)
	ring2_client_call_register(dispatch_client_call)
}
