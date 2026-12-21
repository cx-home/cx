module cxnet

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// stdlib_ftp_register.v — cx-platform/ftp's registration (RULED: RS-18's
// per-family split; cx-private #1458). The family ships in cx-platform-net
// beside net, so net's own registrar calls this one and net's effect-point
// rows carry these beside its own: the composer in cx-platform-xap names
// the net FAMILY, and a module of this repository joins it without a line
// in another repository.

// ftp_gated_prims — every builtin of the family, each charging `net` at its
// own effect point (security.md §2.1; ftp.md §8: `open`, `close` and the
// seven file-surface verbs reach these, and the data connection is charged
// like the control connection; the in-process test server's three besides).
pub const ftp_gated_prims = ['ftp-connect', 'ftp-exchange', 'ftp-starttls', 'ftp-login',
	'ftp-established', 'ftp-close', 'ftp-data-dial', 'ftp-data-listen', 'ftp-data-accept',
	'ftp-data-secure', 'ftp-data-read', 'ftp-data-write', 'ftp-data-close', 'ftp-test-server',
	'ftp-test-server-stop', 'ftp-test-server-file']

pub fn ftp_ring2_register() {
	ring2_impure_register(ftp_gated_prims)
	ring2_builtin_register(ftp_stdlib_builtin, 'ftp')
	// io's ftp:// address (and ftps://) is carried by this family (DESIGN-2125
	// §3.1); io_carriers_install (io_carriers.v) installs it, linked by need
	// (cx-private#2125 P10X)
}

pub fn ftp_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in ftp_gated_prims {
		t[n] = 'net'
	}
	return t
}
