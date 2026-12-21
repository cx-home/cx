module fabric

import code

// fabric_cli_verbs_register_d_cx_platform.v — cx-platform-fabric's CLI verb
// reaches cx's verb table through code's CLI verb registry (RULED: D73a,
// D71a, RS-18).
//
// Until D73a (and until this repository's own K3 extraction) this entry sat
// in cx-private's vcx/cmd/platform_verbs_d_cx_platform.v, whose table
// constructed the `fabric-serve` SubcommandSpec by name, naming
// run_fabric_serve as a same-module function of `module main` — the same
// wall the store leave found for its own four verbs. The entry below is
// that table's, byte for byte — name, summary and help — and fabric's own
// init() (this file) registers it; cx's table lists it in its
// absent_platform_verbs order, so the `cx --help` catalog is unchanged.
// Platform builds only, like the handler (the `_d_cx_platform` suffix).

// fabric_cli_verbs_register installs fabric's one verb.
fn fabric_cli_verbs_register() {
	code.register_cli_verb(code.CliVerb{
		name:    'fabric-serve'
		summary: 'Run the CX fabric eventing daemon from a config.'
		help:    [
			'Usage: cx fabric-serve --config PATH [--allow-net[=host:port]] [--allow-*]',
			'',
			'Runs the single-node cx-fabric served tier: loads + validates the',
			'fabric.service.cx config, mounts the configured fabrics (journal-backed',
			'durable streams + transient channels), and serves XSP-AUTH-attached',
			'clients over raw XSP frames until SIGTERM/SIGINT, then drains.',
			'Health/ready probes ride the optional [health addr=…] listener',
			'(compatible with `cx store-health --url`).',
		]
		run:     run_fabric_serve
	}) or { panic(err) }
}

// fabric's init() lives in bundled_sources.v (compiled in every profile, the
// wasm bundle included); it calls fabric_cli_verbs_register under cx_platform.

// cli_verbs_register is the composer's call in the link kit (cx-private#2008).
pub fn cli_verbs_register() {
	fabric_cli_verbs_register()
}
