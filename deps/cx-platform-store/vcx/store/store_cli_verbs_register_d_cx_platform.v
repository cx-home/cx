module store

import code

// store_cli_verbs_register_d_cx_platform.v — cx-platform-store's CLI verbs reach
// cx's verb table through code's CLI verb registry (RULED: D73a, D71a, RS-18).
//
// Until D73a these four entries sat in cx-private's
// vcx/cmd/platform_verbs_d_cx_platform.v, whose table called run_store_serve,
// run_store_health, run_store_rotate_kek and run_store_mint_principal as
// same-module functions of `module main`, so their three files could not leave
// with this repository. The entries below are that table's, byte for byte —
// name, summary and help — and the store's own init() (store_grpc_call_auth.v)
// registers them; cx's table lists them in its absent_platform_verbs order, so
// the `cx --help` catalog is unchanged. Platform builds only, like the
// handlers (the `_d_cx_platform` suffix).

// store_cli_verbs_register installs the store's five verbs.
fn store_cli_verbs_register() {
	code.register_cli_verb(code.CliVerb{
		name:    'store-serve'
		summary: 'Run the CX store service daemon from a config.'
		help:    [
			'Usage: cx store-serve (--config PATH [--init | --join xsp://host:port [--join-token-env NAME]] | --k8s-pod | --operator) [--allow-net[=host:port]] [--allow-*]',
			'',
			'Runs the single-node CX store service daemon: loads + validates the',
			'cxstore.service.cx config, opens the store mount, and serves until',
			'SIGTERM/SIGINT, then drains gracefully.',
		]
		run:     run_store_serve
	}) or { panic(err) }
	code.register_cli_verb(code.CliVerb{
		name:    'store-health'
		summary: 'Store readiness probe (exit 0 iff accepting).'
		help:    [
			'Usage: cx store-health --url READY_URL',
			'',
			'Readiness probe for the store daemon (Docker HEALTHCHECK / systemd / LB):',
			'exit 0 iff the daemon at READY_URL reports accepting, else non-zero.',
		]
		run:     run_store_health
	}) or { panic(err) }
	code.register_cli_verb(code.CliVerb{
		name:    'store-rotate-kek'
		summary: 'Rotate a store key-encryption key (re-wrap envelopes).'
		help:    [
			'Usage: cx store-rotate-kek --url STORE_URL --encrypt-key-id OLD --new-key-id NEW',
			'',
			"Re-wraps every at-rest envelope's data key under the new tenant KEK",
			'(payloads and content addresses untouched; atomic per object, resumable,',
			'fail-closed) and prints the [rotation-report ...].',
			'Requires env CX_STORE_KEK_<OLD> and CX_STORE_KEK_<NEW> (64 hex chars each).',
		]
		run:     run_store_rotate_kek
	}) or { panic(err) }
	code.register_cli_verb(code.CliVerb{
		name:    'store-mint-principal'
		summary: 'Mint an XSP-AUTH principal offline (seed file + [grant …] stanza).'
		help:    [
			'Usage: cx store-mint-principal --id NAME --seed-file PATH --caps "read write"',
			'                               [--for grant|identity] [--force]',
			'',
			'Mints one XSP-AUTH principal entirely OFFLINE — the clean-state bootstrap',
			'for a deny-by-default daemon. Generates an Ed25519 seed, derives its',
			'did:key, writes the seed to PATH (mode 0600; never printed), and prints',
			"the daemon-config row for the service config's [xsp ...] section plus",
			"the client's xsp-did / xsp-seed-env open-opts.",
			'',
			'Nothing transits a wire and no store is opened. Config remains the SOLE',
			'authority: the minted principal is inert until an operator splices the',
			'printed grant into the daemon config.',
			'  --id NAME         principal name; derives the seed env var CX_XSP_SEED_<NAME>',
			'  --seed-file PATH  where the 32-byte seed lands, as hex, mode 0600',
			'  --caps CLASSES    REQUIRED for --for grant: space-separated capabilities',
			'                    for the printed row — the §6.1 classes: read write',
			'                    delete admin peer compute snapshot-sign.',
			'                    There is no default — the authority a grant carries is',
			'                    an explicit choice at mint time. Refused with',
			'                    --for identity, whose row carries no caps.',
			'  --for ROW         which daemon row to print: `grant` (default) = the',
			'                    [xsp [grants [grant ...]]] row authorizing this',
			"                    principal; `identity` = the daemon's OWN",
			'                    [xsp [identity did= seed-env=]] responder row',
			'  --force           replace an existing seed file (invalidates its DID)',
			'',
			'--id must be the CANONICAL spelling of its env var: lowercase, `-` for',
			'word breaks. CX_XSP_SEED_<NAME> upper-cases the id and folds `-` to `_`,',
			'so `fleet-ops`, `fleet_ops`, `Fleet-Ops` and `FLEET_OPS` would all derive',
			'CX_XSP_SEED_FLEET_OPS — two principals minted under two of those spellings',
			'would silently share ONE seed variable, and only the last one exported',
			'would work. Accepting the canonical spelling alone makes the derivation',
			'collision-free by construction; the others are refused, naming both the',
			'canonical id and the env var they would have shared.',
		]
		run:     run_store_mint_principal
	}) or { panic(err) }
	// cx-private#2036 S7: the operator's own word (cx's absent_platform_verbs
	// names it after store-mint-principal)
	code.register_cli_verb(code.CliVerb{
		name:    'store-operator'
		summary: 'Run the cx store operator (reconciles a CxStoreCluster in its cluster).'
		help:    [
			'Usage: cx store-operator',
			'',
			'Runs the cx store operator inside a Kubernetes cluster: every',
			'CX_OPERATOR_INTERVAL_MS it reads the CxStoreCluster named by CX_STORE_RELEASE',
			"(in POD_NAMESPACE), its StatefulSet and Pods and each node's store status, and",
			'takes the next step (join, drain, restart, decommission, rereplicate,',
			"rotate-cert), one node out of service at a time. The Helm chart's operator",
			'Deployment runs it (tooling/cxstore/chart).',
		]
		run:     run_store_operator
	}) or { panic(err) }
}

// cli_verbs_register is the composer's call in the link kit (cx-private#2008).
pub fn cli_verbs_register() {
	store_cli_verbs_register()
}
