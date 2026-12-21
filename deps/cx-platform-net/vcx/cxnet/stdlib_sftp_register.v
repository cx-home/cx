module cxnet

import code {
	ring2_builtin_register,
	ring2_impure_register,
}

// stdlib_sftp_register.v — cx-platform/sftp's registration (RULED: RS-18's
// per-family split; cx-private #1457). The family ships in cx-platform-net
// beside net, so net's own registrar calls this one and net's effect-point
// rows carry these beside its own: the composer in cx-platform-xap names
// the net FAMILY, and a module of this repository joins it without a line
// in another repository.

// sftp_gated_prims — every builtin of the family, each charging `net` at its
// own effect point (security.md §2.1; sftp.md §8: `open`, `close` and the
// seven file-surface verbs, and the in-process test server's three).
pub const sftp_gated_prims = ['sftp-connect', 'sftp-auth', 'sftp-close', 'sftp-list', 'sftp-stat',
	'sftp-get', 'sftp-put', 'sftp-rename', 'sftp-remove', 'sftp-mkdir', 'sftp-test-server',
	'sftp-test-server-stop', 'sftp-test-server-file']

pub fn sftp_ring2_register() {
	ring2_impure_register(sftp_gated_prims)
	ring2_builtin_register(sftp_stdlib_builtin, 'sftp')
	// io's sftp:// address is carried by this family (DESIGN-2125 §3.1);
	// io_carriers_install (io_carriers.v) installs it, linked by need
	// (cx-private#2125 P10X)
}

pub fn sftp_capability_gated_prims() map[string]string {
	mut t := map[string]string{}
	for n in sftp_gated_prims {
		t[n] = 'net'
	}
	return t
}
