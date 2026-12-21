module cxnet

import code {
	ring2_builtin_register,
	ring2_impure_register,
	ring2_min_args_register,
}

// stdlib_net_register.v — cx-platform/net's registration
//
// RS-18 (#1591 item 12, owner D20a; ledger/rulings_2026_09_22_repo_split_followups.md):
// builtin registration splits PER FAMILY and lives in the family's own files,
// so the repository that ships the socket surface ships the file that
// makes its verbs reachable. This file carried no line of its own before the
// split — every line below moved VERBATIM out of ring2_register.v, which is
// now the composer that calls net_ring2_register() and nothing else about this
// family. `registry/repos.cxd` sends this path to **cx-platform-net** by the same
// first-match rule that sends stdlib_net.v there.

// net_ring2_register — the net pack's purity classification and its env-free
// dispatcher.
pub fn net_ring2_register() {
	ring2_impure_register([
		// net
		'net-accept', 'net-accept-iter', 'net-chunk-iter', 'net-close',
		'net-dial', 'net-dial-dtls', 'net-dial-tcp', 'net-dial-tls',
		'net-dial-udp', 'net-dial-unix', 'net-flush', 'net-is-eof',
		'net-is-open', 'net-line-iter', 'net-listen', 'net-listen-dtls',
		'net-listen-tcp', 'net-listen-tls', 'net-listen-udp',
		'net-listen-unix', 'net-local-addr', 'net-peer-cert', 'net-read-all',
		'net-read-all-bytes', 'net-read-bytes', 'net-read-exact',
		'net-read-line', 'net-recv', 'net-recv-from', 'net-remote-addr',
		'net-resolve', 'net-send', 'net-send-to', 'net-set-deadline',
		'net-set-opt', 'net-shutdown', 'net-tls-accept', 'net-tls-info',
		'net-tls-wrap', 'net-write-bytes', 'net-write-line',
		'net-write-string',
	])
	// ── env-free chain (stdlib_builtin) ──────────────────────────────
	ring2_builtin_register(net_stdlib_builtin, 'net')
	// the floors of its natives (min_args.v; cx-platform-net#35)
	ring2_min_args_register(net_min_args)
	// cx-platform/ftp ships in this repository beside net and registers
	// with it (stdlib_ftp_register.v; cx-private #1458).
	ftp_ring2_register()
	// cx-platform/sftp ships in this repository beside net and registers
	// with it (stdlib_sftp_register.v; cx-private #1457).
	sftp_ring2_register()
	// cx-platform/s3 ships in this repository beside net and registers with
	// it (stdlib_s3_register.v; DESIGN-2125 piece P4, cx-private#2125).
	s3_ring2_register()
	// the Arrow Flight SQL client ships in this repository beside net, over its
	// HTTP/2 framing and HPACK (flight_sql.v; cx-private #1096).
	flight_ring2_register()
	// io's remote carriers (io_carriers.v; cx-private#2125 P10X): installed
	// here so cx carries them, and a pack line of their own that an
	// executable links for an io closure. LAST: the registrations after the
	// installer's line belong to its pack.
	io_carriers_install()
}

// net_capability_gated_prims — net's rows of the security.md §2.1 effect-point
// mirror (RULED: tables-1a; #827). The composer
// (platform_capability_gated_prims, ring2_register.v) unions the families'
// contributions; a family that is not compiled in contributes no row.
//
// Every name charges `net`, verified at its guard site: stdlib_net.v gates
// every name in net_gated_prims with cap_guard('net', resource) before any
// work. The capability-free members of the pack (parse-addr / addr->string /
// close / is-open / local-addr / remote-addr) are deliberately absent from
// that list and therefore from this map.
pub fn net_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in net_gated_prims {
		t[n] = 'net'
	}
	// ftp's rows (ftp.md §8), beside net's: the same capability, and the
	// same repository.
	for n, c in ftp_capability_gated_prims() {
		t[n] = c
	}
	// sftp's rows (sftp.md §8), beside net's: the same capability, and the
	// same repository.
	for n, c in sftp_capability_gated_prims() {
		t[n] = c
	}
	// cx-platform/s3's rows, beside net's (DESIGN-2125 piece P4).
	for n, c in s3_capability_gated_prims() {
		t[n] = c
	}
	return t
}
